-- tree_farm.cycle: one pass of the spec's cycle and the species identification. Spec: "Cycle", "Species
-- identification", "Fuel", "Delivery", "Saved state and recovery", "Status screen".
--
--   inspect front -> sapling of the species: wait (one poll) | air: plant | species log: chop -> refuel -> plant
--   -> (2x2) top up -> deliver | anything else: status `blocked`, poll.
--
-- The env table (built by tree_farm.main; tests/tree/env.lua builds one on a fake world):
--   turtle       the turtle API (inspect, select, refuel, dropDown, ...)
--   peripheral   the peripheral API (hasType and wrap, used for the delivery chest and the collector)
--   sleep(s)     sleeps s seconds (the CC `sleep`); every wait goes through it, the cycle never loops without it
--   clock()      seconds as a number (os.epoch("utc") / 1000); the growth note and nothing else uses it
--   cfg          the loaded config (tree_farm.config)
--   state        the versioned saved state table; the cycle owns phase, status, notices, counters, chop, species,
--                size, plane, logFuel, firstFuelDone
--   saveState()  writes `state` to /tree_farm.dat (turtle_lib.state); every change of the cycle goes through it
--   makeRig(record, size) -> rig   builds the tree_farm.rig on the program's pose and state (needed once the species
--                is known); the cycle stores the result in env.rig, the record in env.record, the size in env.size
--   rig, record, size   filled by M.restore / M.step; main may set rig and record before the first step
-- Everything above is injected, so the same code runs on a fake turtle.
--
-- state.phase: "wait" | "chop" | "plant" | "deliver" (spec "Saved state"); saved before the phase's work starts, so a
-- reboot resumes inside it: chop continues the routine from its own saved intent, plant re-inspects and plants the
-- missing cells, deliver drops again (idempotent). state.chop is replaced by a fresh table when the delivery ends
-- (the routines keep chop.mode = "done" until then, and plant.run needs it).
-- state.status = { code, detail } and state.notices = { [code] = detail }: see tree_farm.status.
-- state.counters = { trees, limbsLeft, lastGrowthAt }. A tree is counted, limbsLeft added and the chop cleared in one
-- save, so a reboot never counts twice.
--
-- A step ends after one poll (inspect + env.sleep), or earlier at any status that needs a poll. Chop statuses:
--   done            refuel to floor + 30, phase plant
--   inventory_full  deliver at home; resume only when a slot is free afterwards, at most MAX_TRIPS times per step;
--                   otherwise status delivery_full / inventory_full and the chop waits (phase stays chop, one
--                   delivery attempt per poll, no walking into the tree)
--   cap_reached     status + notice, the chop stays saved: it halts until Shaka resets (the routine never extends its cap)
--   low_fuel        status, retried at the next poll (nothing moves while the fuel is short)
--   blocked         status, retried after BLOCKED_BACKOFF polls (every retry walks into the tree)
--   unknown_pose, pending_recovery   status lost; save_failed   status save_failed
-- A chest below home is required before any chop starts and before any delivery (inventory.deliver drops down; with
-- nothing below that would put items on the ground): without one the status is no_chest and nothing is dropped.
-- Crashes (the fake's error("crash", 0)) are never caught here: nothing in this module uses pcall around the turtle.
local species = require("tree_farm.species")
local inventory = require("tree_farm.inventory")
local plant = require("tree_farm.plant")
local saplings = require("tree_farm.saplings")
local status = require("tree_farm.status")
local abort = require("tree_farm.abort")
local util = require("turtle_lib.util")

local M = {}

M.STATE_VERSION = 3
M.START_MIN = 12 -- spec "Fuel": a chop never starts below this with no log to burn
M.FUEL_SLACK = 30 -- refuel and deliver at floor + this
M.GROWTH_NOTE_SECONDS = 20 * 60 -- spec "Waiting": the watchdog line after 20 minutes
M.MAX_TRIPS = 8 -- inventory_full deliveries inside one step
M.BLOCKED_BACKOFF = 10 -- polls before a blocked chop is tried again (each try is a walk into the tree)
local MAX_PHASE_HOPS = 8 -- a step passes chop -> plant -> deliver -> wait at most once

local FAMILY_MODULE = { column = "tree_farm.chop_column", follow = "tree_farm.chop_follow", plane = "tree_farm.chop_plane" }
local POSE_STATUS = { unknown_pose = true, pending_recovery = true }

-- Helpers -------------------------------------------------------------------------------------------------------

-- env.redraw (optional, set by main) shows a changed status at once instead of after the step; it is called only
-- on a change and never in the wait poll, so a poll stays one inspect and one sleep.
local function setStatus(env, code, detail)
  if status.set(env.state, code, detail) then
    env.saveState()
    if env.redraw then
      env.redraw()
    end
  end
end

local function setNotice(env, code, detail)
  if status.notice(env.state, code, detail) then
    env.saveState()
  end
end

-- The collector notices, at home with the facing of the tree. A species that needs a collector (measured: its leaf
-- cutting does not keep it in saplings), or any species that ran out of saplings without one (state keeps the
-- notice), gets `collector_needed`; every other species without a collector gets `no_collector`. Never both.
-- hasCollector is nil when it cannot be told: nothing changes then.
function M.collectorNotices(env, hasCollector)
  local state = env.state
  if hasCollector == nil then
    return
  end
  if hasCollector then
    setNotice(env, "collector_needed", nil)
    setNotice(env, "no_collector", nil)
    return
  end
  local record = env.record
  local size = env.size or state.size or env.cfg.size
  local needs = record and record.needsCollector(size)
  if needs or state.notices.collector_needed then
    local was = state.notices.collector_needed
    setNotice(env, "collector_needed", { species = state.species, measured = (needs or (was and was.measured)) and true or false })
    setNotice(env, "no_collector", nil)
  else
    setNotice(env, "no_collector", { size = size })
  end
end

-- The furnace (charcoal mode only; logs mode never reaches any of this) ----------------------------------------------

-- env.furnace is the service's own runtime table ({ busy, logs, blocked, pulled }); this module only reads busy.
-- nil (a fresh start or reboot) counts as busy, so the first pass at home looks.
local function furnaceBusy(env)
  return env.furnace == nil or env.furnace.busy
end

-- The first look at the furnace after a start (once, runtime flag): at home facing front, wake (the one turn pair of
-- a tool turtle that sees no side yet) and set the no_furnace notice from what is there. A failed turn
-- leaves the flag down and sets env.wakeFailed for the rest of this step: no service, and no second wake before the
-- next step (M.step clears it). Returns true when the furnace may be served.
local function furnaceReady(env)
  if env.furnaceChecked then
    return true
  end
  if env.wakeFailed then
    return false
  end
  local furnace = require("tree_farm.furnace")
  if not furnace.atHomeFacingFront(env.rig) then
    return false
  end
  local side = furnace.wake(env)
  if side == false then
    env.wakeFailed = true
    return false
  end
  env.furnaceChecked = true
  setNotice(env, "no_furnace", side == nil and {} or nil)
  return true
end

-- One service pass: wake first (once per start), then the service. Only in charcoal mode; the service itself
-- refuses to act away from home or off front.
local function serveFurnace(env)
  env.furnaceServed = true -- once per step at most from the poll (see poll)
  if env.cfg.deliver == "charcoal" and furnaceReady(env) then
    require("tree_farm.furnace").service(env)
  end
end

local function poll(env)
  -- the stop polls at home too: a busy furnace is served once per step (not again when a delivery or the wait
  -- already did); an idle one, or a turtle away from home, costs no peripheral call
  if env.cfg.deliver == "charcoal" and not env.furnaceServed and furnaceBusy(env) then
    serveFurnace(env)
  end
  env.sleep(env.cfg.pollSeconds)
end

-- Sets the status, polls once, ends the step.
local function stop(env, code, detail)
  setStatus(env, code, detail)
  poll(env)
  return "stop"
end

local function normalize(state)
  state.version = state.version or M.STATE_VERSION
  state.counters = state.counters or {}
  state.counters.trees = state.counters.trees or 0
  state.counters.limbsLeft = state.counters.limbsLeft or 0
  state.notices = state.notices or {}
end

local function atHome(c)
  return c and c.f == 0 and c.r == 0 and c.y == 0
end

local function flat(why)
  local detail = {}
  for k, v in pairs(why) do
    if k ~= "code" and type(v) ~= "table" then
      detail[k] = v
    end
  end
  return detail
end

-- Species identification -----------------------------------------------------------------------------------------

-- extraSpecies entries { ["mod:sapling"] = def } go into the species table once per env.
local function loadExtras(env)
  if env.extrasLoaded then
    return env.extrasError
  end
  env.extrasLoaded = true
  local names = {}
  for name in pairs(env.cfg.extraSpecies or {}) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local def = util.copy(env.cfg.extraSpecies[name])
    if type(def) ~= "table" then
      env.extrasError = { code = "bad_extra_species", name = name, reason = "must be a table" }
      return env.extrasError
    end
    def.key = def.key or name
    def.saplings = def.saplings or { name }
    local ok, err = abort.call(species.extend, def)
    if not ok then
      env.extrasError = { code = "bad_extra_species", name = name, reason = tostring(err) }
      return env.extrasError
    end
  end
end

-- The size of the tree for a record, or nil, why.
local function sizeFor(env, record)
  local sizes = record.sizes
  local wanted = env.cfg.size
  if #sizes == 1 and sizes[1] == 2 then
    return 2 -- dark oak: always 2x2, the key is ignored
  end
  for _, size in ipairs(sizes) do
    if size == wanted then
      return size
    end
  end
  return nil, { code = "bad_size", species = record.key, size = wanted, allowed = table.concat(sizes, " or ") }
end

local function accept(env, record, source, extra)
  if record.refused then
    return nil, { code = "refused", species = record.key, reason = record.refused }
  end
  local size, why = sizeFor(env, record)
  if not size then
    return nil, why
  end
  local info = { source = source, size = size, warnings = {} }
  for k, v in pairs(extra or {}) do
    info[k] = v
  end
  return record, info
end

local function unknownSpecies(name)
  return { code = "unknown_species", name = name, hint = "add it to tree_farm.cfg (extraSpecies)" }
end

-- identify(env) -> record, info | nil, why
--   info = { source = "saved" | "front" | "inventory" | "collector", size, slot?, warnings = { "mixed_saplings" }? }
--   why  = { code, ... } with code refused (species, reason), bad_size (species, size, allowed), unknown_species
--          (name, hint), bad_extra_species (name, reason) or out_of_saplings. Only looks: no turtle action.
function M.identify(env)
  local err = loadExtras(env)
  if err then
    return nil, err
  end
  local state = env.state
  if state.species then
    local record = species.byKey(state.species)
    if not record then
      return nil, { code = "unknown_species", name = state.species, hint = "add it to tree_farm.cfg (extraSpecies)" }
    end
    return record, { source = "saved", size = state.size or record.size, warnings = {} }
  end
  -- 1. the block in front: a sapling or log of the table
  local found, block = env.turtle.inspect()
  if found and type(block) == "table" and type(block.name) == "string" then
    local record = species.byBlock(block.name)
    if record then
      return accept(env, record, "front")
    end
    if type(block.tags) == "table" and block.tags["minecraft:saplings"] then
      return nil, unknownSpecies(block.name)
    end
  end
  -- 2. the lowest inventory slot holding a species item; 3. else an unknown sapling by tag
  local scan = inventory.scan(env.turtle)
  local first, unknown, mixed
  for slot = 1, scan.size do
    local s = scan.slots[slot]
    if s then
      local record = species.byItem(s.name)
      if record then
        if not first then
          first = { record = record, slot = slot }
        elseif record ~= first.record then
          mixed = true
        end
      elseif not unknown and s.tags["minecraft:saplings"] then
        unknown = s.name
      end
    end
  end
  if first then
    local record, info = accept(env, first.record, "inventory", { slot = first.slot })
    if record and mixed then
      info.warnings[#info.warnings + 1] = "mixed_saplings"
    end
    return record, info
  end
  if unknown then
    return nil, unknownSpecies(unknown)
  end
  -- 4. The collector can establish the species without taking anything or changing the facing.
  local firstSlot, firstRecord, mixedCollector
  for slot, stack in pairs(saplings.collectorStacks(env.peripheral, "back") or {}) do
    local record = type(stack) == "table" and species.byItem(stack.name)
    if type(slot) == "number" and record then
      mixedCollector = mixedCollector or (firstRecord ~= nil and firstRecord ~= record)
      if not firstSlot or slot < firstSlot then
        firstSlot, firstRecord = slot, record
      end
    end
  end
  if firstRecord then
    local record, info = accept(env, firstRecord, "collector", { slot = firstSlot })
    if record and mixedCollector then
      info.warnings[1] = "mixed_saplings"
    end
    return record, info
  end
  return nil, { code = "out_of_saplings", first = true }
end

-- Fuel ----------------------------------------------------------------------------------------------------------

-- Raises the fuel level to target: in charcoal mode first with charcoal from the delivery chest (one fetch, only here,
-- only when the tank is below target), then with species logs for what remains. Saves state.logFuel when it was
-- measured. Logs mode never touches the chest for fuel.
local function refuelTo(env, target)
  local fuel = env.turtle.getFuelLevel()
  if fuel == "unlimited" or fuel >= target then
    return fuel
  end
  if env.cfg.deliver == "charcoal" then
    local furnace = require("tree_farm.furnace")
    furnace.fetchCharcoal(env, math.ceil((target - fuel) / furnace.CHARCOAL_FUEL))
    fuel = env.turtle.getFuelLevel()
    if fuel >= target then
      return fuel
    end
  end
  if inventory.logs(inventory.scan(env.turtle), env.record) == 0 then
    return fuel -- nothing to burn: no turtle action, so a short tank polls without work
  end
  local after, logFuel = inventory.refuel(env.turtle, env.record, target, env.state.logFuel)
  if logFuel ~= env.state.logFuel then
    env.state.logFuel = logFuel
    env.saveState()
  end
  return after
end

-- The refuel command, at home: the fuel the deliveries aim at (floor + FUEL_SLACK), by the usual path (refuelTo:
-- charcoal from the chest in charcoal mode, then logs the turtle carries) and, when the tank is still short, species
-- logs from the delivery chest (a logs-mode farm keeps its wood there). The logs are fetched one stack at a time into
-- a free slot, burned only as far as needed, and what is left goes back into the chest. Saves state.logFuel when it
-- measured a new value; the caller clears the refuel request.
local FETCH_ROUNDS = 4 -- stacks fetched at most, so a chest of logs cannot keep the turtle busy for long

function M.refuelNow(env)
  local target = species.fuelFloor(env.record, env.size) + M.FUEL_SLACK
  local fuel = refuelTo(env, target)
  if fuel == "unlimited" then
    return fuel
  end
  local furnace = require("tree_farm.furnace")
  local per = env.state.logFuel or 15
  for _ = 1, FETCH_ROUNDS do
    if fuel >= target then
      break
    end
    local burned = furnace.fetchFuel(env, math.ceil((target - fuel) / per), function(name)
      return env.record.logs[name] and true or false
    end)
    if burned == 0 then
      break
    end
    local after = env.turtle.getFuelLevel()
    if burned > 0 and after > fuel then
      local measured = math.floor((after - fuel) / burned + 0.5)
      if measured > 0 and measured ~= env.state.logFuel then
        env.state.logFuel, per = measured, measured
        env.saveState()
      end
    end
    fuel = after
  end
  return fuel
end

-- First start only (spec "Fuel"): below START_MIN, the lowest slot holding any fuel is burned, saplings excepted.
local function firstStartFuel(env)
  local state, turtle = env.state, env.turtle
  state.firstFuelDone = true
  local fuel = turtle.getFuelLevel()
  if fuel ~= "unlimited" and fuel < M.START_MIN then
    local scan = inventory.scan(turtle)
    local previous = turtle.getSelectedSlot()
    local selected
    for slot = 1, scan.size do
      local s = scan.slots[slot]
      if s and not inventory.isSapling(s) and fuel < M.START_MIN then
        turtle.select(slot)
        selected = true
        while fuel < M.START_MIN and turtle.getItemCount(slot) > 0 and turtle.refuel(1) do
          fuel = turtle.getFuelLevel()
        end
      end
    end
    if selected then
      turtle.select(previous)
    end
  end
  env.saveState()
end

-- Logs to keep when delivering so the fuel can reach floor + FUEL_SLACK: none once the fuel is there (the cycle burns
-- first), so only a tank that logs could not fill keeps its logs.
local function keepLogs(env, target)
  local fuel = env.turtle.getFuelLevel()
  if fuel == "unlimited" or fuel >= target then
    return 0
  end
  local logs = inventory.logs(inventory.scan(env.turtle), env.record)
  local per = env.state.logFuel or 15
  return math.min(logs, math.ceil((target - fuel) / per))
end

-- Locking and restoring ---------------------------------------------------------------------------------------

local function lock(env, record, info)
  local state = env.state
  state.species, state.size = record.key, info.size
  state.plane = info.size == 2 and env.cfg.plane or nil
  state.phase = state.phase or "wait"
  state.chop = state.chop or { path = {}, moves = 0 }
  setNotice(env, "mixed_saplings", #info.warnings > 0 and {} or nil)
  env.record, env.size = record, info.size
  env.saveState()
end

-- With a species locked in the state: record, size and rig into env. true | false, why.
function M.restore(env)
  local state = env.state
  normalize(state)
  if not state.species then
    return false, { code = "out_of_saplings", first = true }
  end
  local record, info = M.identify(env)
  if not record then
    return false, info
  end
  env.record, env.size = record, info.size
  if not env.rig then
    local rig, err = env.makeRig(record, info.size)
    if not rig then
      return false, { code = "bad_state", reason = tostring(err) }
    end
    env.rig = rig
  end
  return true
end

-- Delivery ------------------------------------------------------------------------------------------------------

local function surplusNotice(env, left)
  if left ~= nil then
    setNotice(env, "sapling_surplus", left > 0 and { count = left } or nil)
  end
end

local function topUp(env)
  local collector = env.startCollector
  env.startCollector = nil
  local _, why, left = saplings.topUp(env.rig, env.record, env.cfg, collector)
  surplusNotice(env, left)
  return why
end

-- At home. Return surplus to the collector, refuel, then deliver eligible items below.
-- All saplings that the collector could not take remain in the turtle.
local function deliverNow(env)
  if not inventory.chestBelow(env.turtle, env.peripheral) then
    return "no_chest"
  end
  surplusNotice(env, saplings.returnSurplus(env.rig, env.record, env.cfg))
  local target = species.fuelFloor(env.record, env.size) + M.FUEL_SLACK
  refuelTo(env, target)
  local result = inventory.deliver(env.turtle, env.record, keepLogs(env, target))
  serveFurnace(env) -- the new logs go into the furnace at once
  if result == "delivery_full" then
    setNotice(env, "delivery_full", {})
  else
    setNotice(env, "delivery_full", nil)
  end
  return result
end

-- Phases --------------------------------------------------------------------------------------------------------

local function heldSaplings(env)
  return inventory.saplings(inventory.scan(env.turtle), env.record)
end

-- true | false, status code, detail
local function gates(env)
  local turtle = env.turtle
  if not inventory.chestBelow(turtle, env.peripheral) then
    return false, "no_chest", {}
  end
  local fuel = turtle.getFuelLevel()
  if fuel ~= "unlimited" and fuel < M.START_MIN then
    fuel = refuelTo(env, M.START_MIN)
    if fuel < M.START_MIN then
      return false, "need_fuel", { fuel = fuel, need = M.START_MIN, species = env.state.species }
    end
  end
  topUp(env)
  local need = env.record.freeSlots(env.size)
  local scan = inventory.scan(turtle)
  if scan.free < need then
    local result = deliverNow(env)
    scan = inventory.scan(turtle)
    if scan.free < need then
      return false, result == "delivery_full" and "delivery_full" or "inventory_full", { free = scan.free, need = need }
    end
  end
  return true
end

local function doWait(env)
  local state, rig, turtle = env.state, env.rig, env.turtle
  local c = rig:cell()
  if not (c and atHome(c)) then
    return stop(env, "lost", { reason = "not_home" })
  end
  if rig.pose:get().f ~= 0 then
    local ok, why = rig:turnTo("front")
    if not ok then
      return stop(env, "lost", { reason = why })
    end
  end
  if state.notices.delivery_full then
    deliverNow(env) -- the retry of a full chest: once per poll (serves the furnace too)
  end
  -- The tool check: once per start (the probe is one dig of the empty cell above home, no move), and again at every
  -- poll only while the notice is up, so a turtle that has a tool does no extra work while it waits. nil = cannot tell.
  if state.notices.no_tool or not env.toolChecked then
    env.toolChecked = true
    local missing = rig:toolMissing()
    if missing ~= nil then
      setNotice(env, "no_tool", missing and {} or nil)
    end
  end
  local found, info = turtle.inspect()
  if not found or rig:isEmptySpot(info) then
    state.phase = "plant" -- nothing standing (grass or a snow layer is no tree: the sapling is placed over it)
    env.saveState()
    return "next"
  end
  local name = type(info) == "table" and info.name or "unknown"
  if inventory.saplingSet(env.record)[name] then
    local now = env.clock()
    local dirty = false
    local counters = state.counters
    if counters.lastGrowthAt == nil then
      counters.lastGrowthAt = now
      dirty = true
    end
    local waited = now - counters.lastGrowthAt
    if waited >= M.GROWTH_NOTE_SECONDS then
      dirty = status.notice(state, "no_growth", { minutes = math.floor(waited / 600) * 10, size = env.size }) or dirty
    end
    -- a full delivery chest keeps its status while the turtle waits (the farm is not chopping: the intended signal)
    local code = state.notices.delivery_full and "delivery_full" or state.notices.no_tool and "no_tool" or "waiting"
    dirty = status.set(state, code, {}) or dirty
    if dirty then
      env.saveState()
    end
    poll(env)
    return "stop"
  end
  if not rig:isLog(info) then
    return stop(env, "blocked", { name = name })
  end
  if state.notices.no_tool then
    return stop(env, "no_tool") -- the tree stands but nothing can cut it: no walk, no chop state, the probe above re-checks
  end
  local ok, code, detail = gates(env)
  if not ok then
    return stop(env, code, detail)
  end
  state.chop = { path = {}, moves = 0 }
  state.phase = "chop"
  state.counters.lastGrowthAt = env.clock()
  status.notice(state, "no_growth", nil)
  status.notice(state, "recovered_from_lost", nil) -- a fresh chop: the report of the last recovery has been seen
  env.holdPolls = nil
  env.saveState()
  return "next"
end

local function chopFamily(env)
  local family = env.record.familyFor(env.size)
  return require(FAMILY_MODULE[family]).run(env.rig, env.state)
end

local function doChop(env)
  local state, rig = env.state, env.rig
  if state.notices.no_tool then
    -- stopped for want of a tool: at home one probe says whether it is back; no walk into the tree meanwhile
    local missing = rig:toolMissing()
    if missing then
      return stop(env, "no_tool")
    elseif missing == false then
      setNotice(env, "no_tool", nil) -- the probe's answer is the evidence: the tool is back, no waiting for the hold
      env.holdPolls = nil
    end
  end
  if (env.holdPolls or 0) > 0 then
    env.holdPolls = env.holdPolls - 1
    poll(env)
    return "stop"
  end
  local chop = state.chop
  if chop.fuelStop then
    local now = { fuel = env.turtle.getFuelLevel(), logs = inventory.logs(inventory.scan(env.turtle), env.record) }
    if now.fuel ~= "unlimited" and now.fuel <= chop.fuelStop.fuel and now.logs <= chop.fuelStop.logs then
      return stop(env, "low_fuel", { fuel = now.fuel })
    end
    chop.fuelStop = nil
    env.saveState()
  end
  if chop.stalled then
    -- the last stop was for room: one delivery attempt per poll, no walk into the tree until a slot is free
    local delivered = deliverNow(env)
    if delivered == "no_chest" then
      return stop(env, "no_chest")
    end
    if inventory.scan(env.turtle).free < 1 then
      return stop(env, state.notices.delivery_full and "delivery_full" or "inventory_full", { free = 0 })
    end
    chop.stalled = nil
    env.saveState()
  end
  setStatus(env, "chopping")
  for _ = 1, M.MAX_TRIPS do
    rig.digError = nil -- only the digs of this call may speak for its result
    local result = chopFamily(env)
    if result == "done" then
      state.chop.mode = "done"
      refuelTo(env, species.fuelFloor(env.record, env.size) + M.FUEL_SLACK)
      state.phase = "plant"
      env.saveState()
      return "next"
    elseif result == "inventory_full" then
      local delivered = deliverNow(env)
      if delivered == "no_chest" then
        state.chop.stalled = true -- no walk into the tree until a chest is back (the stalled branch checks it)
        env.saveState()
        return stop(env, "no_chest")
      end
      local free = inventory.scan(env.turtle).free
      if free < 1 then
        state.chop.stalled = true
        env.saveState()
        return stop(env, delivered == "delivery_full" and "delivery_full" or "inventory_full", { free = free })
      end
    elseif result == "cap_reached" then
      setNotice(env, "cap_reached", { moves = state.chop.moves })
      return stop(env, "cap_reached", { moves = state.chop.moves })
    elseif result == "low_fuel" then
      -- no climb back in until fuel or the species log count has risen since this stop
      state.chop.fuelStop = { fuel = env.turtle.getFuelLevel(), logs = inventory.logs(inventory.scan(env.turtle), env.record) }
      env.saveState()
      return stop(env, "low_fuel", { fuel = env.turtle.getFuelLevel() })
    elseif result == "blocked" and rig.digError == "no_tool" then
      -- not "blocked": nothing is in the way, the turtle cannot dig. At home already (a first dig happens at home, a
      -- tool lost in the tree sent the turtle home before this). The probe above brings it back; the hold covers the
      -- cases the probe cannot tell (a block above home).
      setNotice(env, "no_tool", {})
      env.holdPolls = M.BLOCKED_BACKOFF
      return stop(env, "no_tool")
    elseif result == "blocked" then
      env.holdPolls = M.BLOCKED_BACKOFF
      return stop(env, "blocked", { where = "chop" })
    elseif POSE_STATUS[result] then
      return stop(env, "lost", { reason = result })
    elseif result == "save_failed" then
      return stop(env, "save_failed")
    else
      error("cycle: unknown chop status " .. tostring(result), 2)
    end
  end
  state.chop.stalled = true
  env.saveState()
  return stop(env, "inventory_full", { trips = M.MAX_TRIPS })
end

local function doPlant(env)
  local state, rig = env.state, env.rig
  local retry = state.plantDiag or (state.status and state.status.code == "out_of_saplings")
  if not retry then
    setStatus(env, "planting")
  end
  local topUpWhy
  if not state.plantDiag and atHome(rig:cell()) and heldSaplings(env) < saplings.plantingNeed(env.size) then
    local ok, why = rig:turnTo("front")
    if not ok then
      return stop(env, "lost", { reason = why })
    end
    topUpWhy = topUp(env) -- the collector may have filled
    setNotice(env, "no_chest", topUpWhy == "no_chest" and { where = "top-up" } or nil) -- the top-up needs the chest below
  end
  local result, cell, why = plant.run(rig, env.record, env.size)
  local afterChop = state.chop.mode == "done"
  if result == "no_saplings" and topUpWhy == "no_collector" then
    -- backstop for every species, measured or not: nothing to plant and nothing behind the turtle to refill it
    setNotice(env, "collector_needed", { species = state.species, measured = env.record.needsCollector(env.size) })
    setNotice(env, "no_collector", nil)
  end
  if result == "ok" then
    state.counters.lastGrowthAt = env.clock()
    status.notice(state, "out_of_saplings", nil)
    state.phase = afterChop and "deliver" or "wait"
    env.saveState()
    return "next"
  end
  local code, detail
  if result == "no_saplings" then
    code, detail = "out_of_saplings", {}
  elseif not rig:cell() or POSE_STATUS[why] then
    code, detail = "lost", { reason = why or "unknown_pose" }
  elseif why == "no_tool" then
    setNotice(env, "no_tool", {}) -- picking up our own sapling needs a tool too
    code, detail = "no_tool", {}
  elseif result == "bad_soil" then
    code, detail = "bad_soil", { cell = cell, name = why }
  elseif result == "spot_blocked" then
    code, detail = "spot_blocked", { cell = cell }
  else
    code, detail = "plant_failed", { cell = cell, reason = why }
  end
  if afterChop and code ~= "lost" then
    -- The products still go to the chest. Delivery sends diagnosed failures back to planting.
    setStatus(env, code, detail)
    state.phase = "deliver"
    env.saveState()
    return "next"
  end
  return stop(env, code, detail)
end

local function doDeliver(env)
  local state, rig = env.state, env.rig
  if not rig:settleHome() then
    local ok = rig:goHome()
    if not (ok and rig:settleHome()) then
      return stop(env, "lost", { reason = "not_home" })
    end
  end
  local facing, why = rig:turnTo("front")
  if not facing then
    return stop(env, "lost", { reason = why })
  end
  if not (state.plantDiag and state.notices.delivery_full) then
    topUp(env)
  end
  if not state.plantDiag then
    setStatus(env, "delivering")
  end
  local result = deliverNow(env)
  if result == "no_chest" then
    return stop(env, "no_chest")
  end
  if result == "delivery_full" and state.plantDiag then
    -- Keep the planting diagnosis for after delivery and report the current chest condition.
    return stop(env, "delivery_full")
  end
  local chop = state.chop
  local counters = state.counters
  if chop.mode == "done" then
    counters.trees = counters.trees + 1
  end
  if (chop.limbsLeft or 0) > 0 then
    counters.limbsLeft = counters.limbsLeft + chop.limbsLeft
    status.notice(state, "limbs_left", { count = counters.limbsLeft })
  end
  state.chop = { path = {}, moves = 0 }
  state.phase = state.plantDiag and "plant" or "wait"
  if result == "delivery_full" then
    status.set(state, "delivery_full", {})
  end
  env.saveState()
  return "next"
end

-- A queued restart, honoured wherever the farm is stopped (no species, lost, cap_reached, halted: main calls this
-- at every poll too). true when env.restart was called (main stops the command server and the presence, then reboots).
function M.restartNow(env)
  if env.restartFlag and env.restart then
    env.restart()
    return true
  end
  return false
end

-- A queued refuel runs at home in any phase (a farm stopped on low_fuel in the middle of a chop is at home too).
local function refuelRequest(env)
  local state = env.state
  if not (state.refuelAsked and env.rig and env.record) then
    return
  end
  local here = env.rig:cell()
  if here and atHome(here) then
    -- cleared BEFORE the refuel: it yields on turtle calls, and a command that arrives meanwhile sets the wake again
    env.wake = false
    M.refuelNow(env)
    state.refuelAsked = nil
    env.saveState()
  end
end

-- The safe point of the net_lib commands: the wait phase at home, between two phases of the cycle. Returns "stop"
-- when the step ends here (a restart, or the pause hold), else nil. Refuel and restart also run at the top of the
-- step; the pause holds only here, so a running chop, planting and delivery are finished first. Flags are set by
-- tree_farm.commands handlers, which never move the turtle.
local function safePoint(env)
  local state = env.state
  -- a restart or refuel that came in during the phase that just ended acts here, at the boundary, before the pause
  -- holds (a hold sleeps a poll) and before doWait can start a new phase
  if M.restartNow(env) then
    return "stop"
  end
  refuelRequest(env)
  if M.restartNow(env) then -- one that arrived while the refuel was running
    return "stop"
  end
  if not state.paused then
    return nil
  end
  local here = env.rig:cell()
  if not (here and atHome(here)) then
    return nil
  end
  if not (env.restartFlag or state.refuelAsked) then
    env.wake = false
  end
  setStatus(env, "paused", {})
  env.sleep(env.cfg.pollSeconds) -- not poll(): a paused farm serves no furnace
  return "stop"
end

local PHASES = { wait = doWait, chop = doChop, plant = doPlant, deliver = doDeliver }

-- The cycle ----------------------------------------------------------------------------------------------------

function M.step(env)
  local state = env.state
  normalize(state)
  env.furnaceServed, env.wakeFailed = nil, nil -- per step: one poll serve, one wake try
  if M.restartNow(env) then
    return
  end
  refuelRequest(env)
  if not env.rig then
    if not state.species then
      local record, info = M.identify(env)
      if not record then
        return stop(env, info.code, flat(info))
      end
      lock(env, record, info)
      firstStartFuel(env)
    end
    local ok, why = M.restore(env)
    if not ok then
      return stop(env, why.code, flat(why))
    end
  end
  local here = env.rig:cell()
  if not here then
    return stop(env, "lost", { reason = "unknown_pose" })
  end
  if not env.collectorChecked and atHome(here) and env.rig.pose:get().f == 0 then
    -- the one start check of the collector notices, at home facing the tree, in whatever phase the farm resumes
    env.collectorChecked = true
    env.startCollector = inventory.hasInventoryAt(env.peripheral, "back")
    M.collectorNotices(env, env.startCollector)
  end
  if env.cfg.deliver == "charcoal" then
    if not env.furnaceChecked and not state.paused then -- a paused farm does not turn to look for the furnace
      furnaceReady(env) -- the first step at home: wake and the no_furnace notice
    end
  elseif not env.furnaceNoticesCleared then
    -- logs mode: notices left over from an earlier charcoal run would stay forever (once per start, no peripheral call)
    env.furnaceNoticesCleared = true
    for _, code in ipairs({ "no_furnace", "furnace_blocked", "furnace_full" }) do
      setNotice(env, code, nil)
    end
  end
  for _ = 1, MAX_PHASE_HOPS do
    local phase = state.phase or "wait"
    local run = PHASES[phase]
    if not run then
      error("cycle: unknown phase " .. tostring(phase), 2)
    end
    if phase == "wait" and safePoint(env) == "stop" then
      env.startCollector = nil
      return
    end
    if run(env) == "stop" then
      env.startCollector = nil
      return
    end
  end
  env.startCollector = nil
  poll(env) -- never a step without a poll
end

return M
