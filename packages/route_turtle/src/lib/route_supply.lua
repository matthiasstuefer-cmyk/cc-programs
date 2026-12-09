-- Route turtle supply and deposit trips during a job. A build step that runs out of an
-- item (buildBox, blueprint, place, use) calls restock; a dig or take that finds no free
-- slot (digBox, followVein, blueprint, dig, take) calls unload. route_job installs both as hooks on the run
-- (r.restock, r.unload), so shapes and steps never require this module (no cycle).
--
-- A trip: fuel check for the whole round trip plus what the step still needs (`finish`)
-- first; then the pose the turtle leaves from is saved in the job state (st.trip), the
-- turtle travels (route_travel, the job's dig/attack permissions), transfers, travels
-- back to the saved pose and facing, and the trip state goes. A reboot during a trip
-- resumes through M.resume: the trip is abandoned, the turtle travels back, and the step
-- runs again from its saved progress, re-inspecting before it acts.
--
-- Places: supply per item from the job's `supply = { [item | "#tag" | "*"] = place }`,
-- then the library place `supply`; deposit from the job's `deposit`, then the library
-- place `deposit`. The container is in front of the place. Transfers are logged in the
-- transfer log (route_joblog). Raw failure reasons: no_supply_place, no_deposit_place,
-- low_fuel, out_of_items (the supply lacks the item), nothing_to_unload (no slot would
-- come free), target_full, or a travel reason; callers turn them into their step's
-- resumable reason (route_steps.tripFailure).
local route_library = require("src.lib.route_library")
local route_steps = require("src.lib.route_steps")
local route_blocks = require("src.lib.route_blocks")
local route_joblog = require("src.lib.route_joblog")
local route_fuel = require("src.lib.route_fuel")
local route_blueprint = require("src.lib.route_blueprint")
local route_shapes = require("src.lib.route_shapes")
local route_util = require("src.lib.route_util")

local M = {}
-- The resumable reason a step ends with when a trip of this kind cannot finish.
M.REASONS = { supply = "out_of_items", deposit = "inventory_full" }

local STACK = route_util.STACK
local SLOTS = route_util.SLOTS
local fail, save, poseNow = route_steps.fail, route_steps.save, route_steps.poseNow

-- Place name and pose supplying item, or nil.
local function supplyPlace(r, item)
  local map = type(r.job.supply) == "table" and r.job.supply or {}
  local name = map[item] or map["*"] or "supply"
  if route_library.validPose(r.lib.places[name]) then
    return name, r.lib.places[name]
  end
  return nil
end

local function depositPlace(r)
  local name = type(r.job.deposit) == "string" and r.job.deposit or "deposit"
  if route_library.validPose(r.lib.places[name]) then
    return name, r.lib.places[name]
  end
  return nil
end

-- Fuel for here -> goals -> back, plus finish (what the step needs afterwards; the fuel
-- margin when not given): true, or false, low_fuel / no_route.
local function fuelCheck(r, goals, finish)
  local level = r.ctx.turtle.getFuelLevel()
  if type(level) ~= "number" then
    return true
  end
  local back = poseNow(r)
  local cur, moves = back, 0
  local stops = { table.unpack(goals) }
  stops[#stops + 1] = back
  for _, goal in ipairs(stops) do
    local n, why = route_fuel.pathMoves(r.ctx.map, cur, goal, r.now())
    if not n then
      return fail("no_route", { detail = why })
    end
    moves, cur = moves + n, goal
  end
  local need = moves + (finish or r.cfg.fuelMargin or 0)
  if level < need then
    return fail("low_fuel", { need = need, fuel = level })
  end
  return true
end

-- Saves the pose the turtle leaves from, before it moves.
local function leave(r, kind)
  r.st.trip = { kind = kind, back = poseNow(r), reason = M.REASONS[kind] }
  return save(r)
end

-- Travels back to the saved pose (route_travel turns to its facing); the trip state goes.
local function goBack(r)
  local ok, f = r.travel(r, r.st.trip.back)
  if not ok then
    return false, f
  end
  r.st.trip = nil
  return save(r)
end

-- A trip that went wrong on the way or at the place: back first if possible (if not, the
-- trip state stays and resume travels back), then the failure.
local function abandon(r, f)
  goBack(r)
  return false, f
end

-- Items that fit, keeping keepFree slots empty: space on matching stacks plus free slots.
local function capacity(t, item, keepFree)
  local free, space = 0, 0
  for slot = 1, SLOTS do
    if t.getItemCount(slot) == 0 then
      free = free + 1
    elseif route_steps.slotMatch(t, slot, item) > 0 then
      space = space + t.getItemSpace(slot)
    end
  end
  return space + math.max(0, free - keepFree) * STACK
end

-- Takes up to amount of item from the container in front, through route_steps.take with
-- its progress kept in the trip state (non-matching items sucked go back). Logged.
local function fetch(r, item, amount)
  local t, trip = r.ctx.turtle, r.st.trip
  local n = math.min(amount, capacity(t, item, r.job.keepFree or 0))
  if n <= 0 then
    return true
  end
  local before = route_steps.countByName(t)
  trip.before, trip.take = nil, nil
  local ok, f = route_steps.take({ ctx = r.ctx, cfg = r.cfg, st = trip, save = r.save },
    { k = "take", dir = "front", amount = n, item = item })
  trip.before, trip.take = nil, nil
  route_joblog.moved(r, "take", before, route_steps.countByName(t), "front")
  if not ok and f.reason ~= "inventory_full" and f.reason ~= "not_enough_items" and f.reason ~= "take_limit" then
    return false, f -- a partial take is fine: the step uses what came
  end
  return true
end

-- Supply trip. needs: { [item] = count } the rest of the step uses; opts = { require =
-- the item the step lacks now, finish = fuel the step needs afterwards }. Takes what is
-- missing of each item (as much as fits) from its supply place, the required item's place
-- first. true, or false, failure.
function M.restock(r, needs, opts)
  opts = opts or {}
  local t, want = r.ctx.turtle, opts.require
  if want and route_steps.countMatching(t, want) > 0 then
    return true
  end
  local items = {}
  for item in pairs(needs) do
    items[#items + 1] = item
  end
  table.sort(items, function(a, b)
    if a == want or b == want then
      return a == want and b ~= want
    end
    return a < b
  end)
  local byPlace, names = {}, {}
  for _, item in ipairs(items) do
    local left = needs[item] - route_steps.countMatching(t, item)
    local name = left > 0 and supplyPlace(r, item)
    if name then
      if not byPlace[name] then
        byPlace[name], names[#names + 1] = {}, name
      end
      table.insert(byPlace[name], { item = item, n = left })
    elseif item == want then
      return fail("no_supply_place", { item = want })
    end
  end
  if #names == 0 then
    return fail("no_supply_place", { item = want })
  end
  local goals = {}
  for i, name in ipairs(names) do
    goals[i] = r.lib.places[name]
  end
  local ok, f = fuelCheck(r, goals, opts.finish)
  if ok then
    ok, f = leave(r, "supply")
  end
  if not ok then
    return false, f
  end
  for i, name in ipairs(names) do
    ok, f = r.travel(r, goals[i])
    if not ok then
      return abandon(r, f)
    end
    for _, e in ipairs(byPlace[name]) do
      ok, f = fetch(r, e.item, e.n)
      if not ok then
        return abandon(r, f)
      end
    end
  end
  ok, f = goBack(r)
  if not ok then
    return false, f
  end
  if want and route_steps.countMatching(t, want) == 0 then
    return fail("out_of_items", { item = want })
  end
  return true
end

-- How many of each item a deposit keeps: { [item or "#tag"] = count }. Items the job
-- builds with (buildBox cells, blueprint materials) up to the job's count of them; items
-- it places, uses, equips or crafts with (no computable count) one stack each, or the
-- count when larger. Counted over the whole job (nested, called and pattern steps).
function M.keepCaps(r)
  local counted, stacks = {}, {}
  local function add(item, n)
    if type(item) == "string" then
      if n then
        counted[item] = (counted[item] or 0) + n
      else
        stacks[item] = true
      end
    end
  end
  local function walk(list)
    for _, s in ipairs(list or {}) do
      if s.k == "place" or s.k == "use" or s.k == "equip" then
        add(s.item)
      elseif s.k == "craft" then
        for _, item in pairs(s.grid) do
          add(item)
        end
      elseif s.k == "buildBox" then
        add(s.item, #route_shapes.cells("buildBox", s))
      elseif s.k == "blueprint" then
        for item, n in pairs(route_blueprint.materials(s.bp)) do
          add(item, n)
        end
      elseif s.k == "pattern" then
        walk((r.lib.patterns[s.name] or {}).steps)
      end
      walk(s.steps)
      walk(s.elseSteps)
    end
  end
  walk(r.steps)
  for item in pairs(stacks) do
    counted[item] = math.max(counted[item] or 0, STACK)
  end
  return counted
end

-- What a deposit drops: { { slot, n } }, every stack except fuel, keepSlots and up to
-- caps[item] of each kept item. Also whether it empties at least one slot.
local function dropPlan(t, caps, keepSlots)
  local fuel = route_blocks.fuelSlots(t)
  local items, tags = {}, false
  for item in pairs(caps) do
    items[#items + 1] = item
    tags = tags or item:sub(1, 1) == "#"
  end
  table.sort(items)
  local left, plan, frees = route_util.copy(caps), {}, false
  for slot = 1, SLOTS do
    local n = t.getItemCount(slot)
    local info = n > 0 and not fuel[slot] and not keepSlots[slot] and t.getItemDetail(slot, tags)
    if info then
      local keep = 0
      for _, item in ipairs(items) do
        if keep < n and left[item] > 0 and route_util.itemMatches(info, item) then
          local k = math.min(left[item], n - keep)
          left[item], keep = left[item] - k, keep + k
        end
      end
      if keep < n then
        plan[#plan + 1] = { slot = slot, n = n - keep }
        frees = frees or keep == 0
      end
    end
  end
  return plan, frees
end

-- Deposit trip: drops everything except fuel and what the job still builds with
-- (M.keepCaps) into the container at the deposit place. opts = { finish, keep = extra
-- caps (a take keeps what it takes), keepSlots = { [slot] = true } left alone (a take's
-- items held aside) }. Equipped tools are not in the inventory, so they always stay.
-- true (with at least one slot free), or false, failure.
function M.unload(r, opts)
  opts = opts or {}
  local t = r.ctx.turtle
  local _, place = depositPlace(r)
  if not place then
    return fail("no_deposit_place")
  end
  local caps = M.keepCaps(r)
  for item, n in pairs(opts.keep or {}) do
    caps[item] = math.max(caps[item] or 0, n)
  end
  local keepSlots = opts.keepSlots or {}
  local _, frees = dropPlan(t, caps, keepSlots)
  if not frees then
    return fail("nothing_to_unload") -- the trip would free no slot
  end
  local ok, f = fuelCheck(r, { place }, opts.finish)
  if ok then
    ok, f = leave(r, "deposit")
  end
  if not ok then
    return false, f
  end
  ok, f = r.travel(r, place)
  if not ok then
    return abandon(r, f)
  end
  local before = route_steps.countByName(t)
  for _, d in ipairs((dropPlan(t, caps, keepSlots))) do
    local had = t.getItemCount(d.slot)
    t.select(d.slot)
    t.drop(d.n)
    if had - t.getItemCount(d.slot) < d.n then
      f = { reason = "target_full", slot = d.slot }
      break
    end
    r.worked = true
  end
  route_joblog.moved(r, "drop", before, route_steps.countByName(t), "front")
  if not route_steps.emptySlot(t) then
    return abandon(r, f or { reason = "nothing_to_unload" })
  end
  return goBack(r)
end

-- Resumes after a reboot during a trip: travels back to the saved pose and drops the trip
-- (what was fetched stays in the turtle); the step then continues from its progress.
-- true, or false, failure with the step's resumable reason (the trip state stays).
function M.resume(r)
  local reason = r.st.trip.reason
  local ok, f = goBack(r)
  if not ok then
    return route_steps.tripFailure(f, reason)
  end
  return true
end

-- True for a saved trip state.
function M.validTrip(t)
  return type(t) == "table" and M.REASONS[t.kind] ~= nil and t.reason == M.REASONS[t.kind]
    and route_library.validPose(t.back) and (t.before == nil or type(t.before) == "table")
    and (t.take == nil or type(t.take) == "table")
end

return M
