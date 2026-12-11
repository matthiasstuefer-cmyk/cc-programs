-- ranch.cores: the optional Advanced Peripherals automata cores of the ranch turtle, and nothing the module needs them for.
-- Every path here is an extra: with no core attached, hidden, changed or of another family, every entry point answers a
-- closed feature (an ok "pickup_off" / "census_off" with detail.why) and has touched nothing, so the module runs exactly as
-- without. Two uses, each gated by its own switch (cfg.coreCensus, cfg.corePickup) and by fixture evidence:
--   census: the Husbandry core's searchAnimals() observed over the qualified box, mapped to the module's regions by the fixture's
--     plan. A count is an observation only: it refreshes the status and never arms Breed once (that takes a local check).
--   pickup: the regular Weak core's collectItems() into one certified empty slot, for the wool or eggs dropped at a work post,
--     at most two calls per post visit, one fuel and one second each at rate one. The call is a journaled world action.
--
-- Entry points (Ctx = { cfg, species, fixture, route, journal, nav, deps }, deps.peripheral and deps.nowMs needed):
--   new(ctx) -> Cores | nil, Result
--   c:refresh() -> CoreInfo[]                read-only detection of both upgrade sides (turtle_lib.automata), cached for status
--   c:invalidate(side)                       forget the cached core of "left" | "right" (the worker's attach/detach event)
--   c:onTurn()                               the worker's hook after every journaled turn: the first one with a known pose
--                                            detects again (a core can show its methods only after that turn)
--   c:status() -> { census, pickup, cores }  "active" | "fallback" from the cache; cores = the cached CoreInfo list
--   c:census() -> Counts | nil, Result       Counts = { adults, young, source = "husbandry", observedMs }; nil with ok census_off
--                                            (feature closed: why = config | no_plan | no_core | disabled | unavailable | two_cores | no_methods) or wait
--                                            census_unknown (the count is not known: why = uncovered | radius | lost | malformed
--                                            | duplicate | unbounded | foreign | ambiguous). Writes nothing.
--   c:front(station) -> { adult, inLove } | nil, Result   the animal in front of the breeder face, where the plan qualifies it
--   c:pickup(station, remainingPlainMoves) -> Result, integer   the integer is the observed gain
--   c:recover() -> Result, integer           settle a saved pickup intent by the slot deltas after the fixture proves the core's
--                                            queue drained; never replays the call
--   cores.surplus(counts, keepAdults) -> integer | nil
-- Fixture callbacks (censusPlan, pickupSlot, settlePickup): documented in the header of ranch/nav.lua. Core answers are read
-- inside protected calls and shape-checked: a missing, wrong-typed or malformed answer is no evidence.
-- Pickup Result codes (kind): ok: picked_up (detail.amount = the units really gained, itemId; a call may take only part of what it
--   listed and is still a normal pickup, the rest stays for the visit's second call), nothing_to_take (a spent attempt when the call
--   was made; no call, no attempt when the ground was empty), pickup_done (two calls spent at this visit), pickup_off (detail.why
--   = config | fixture | no_core | disabled | unavailable | two_cores | no_methods; a server-disabled core is no core: it wraps with its normal type
--   and its FULL method list, and every call throws "This peripheral is disabled ..." (AP 0.8.2a), see liveCore),
--   settled (recover: a gain; no gain is pickup_uncertain and closes the visit); wait: pickup_cooldown (detail.amount = ms to
--   go), need_fuel (amount = the fuel the call and the way home need), inventory_full, pickup_refused (the core's own refusal,
--   detail.why); blocked: pickup_mixed, pickup_foreign (itemId), pickup_unbounded, pickup_unqualified (the fixture would not
--   certify a slot), fixture_fault (it named a slot that is not an empty non-fuel one), rate_changed / radius_unqualified
--   (amount = what the core says), core_unreadable, core_changed (the last look), pickup_uncertain (a call whose effect the
--   deltas do not show), pickup_unexpected (a slot change no call explains; the post is held in productHold), pickup_unsettled (the
--   core's queue is not proved drained: the intent stays and every world mutation stays off until recover proves it),
--   inventory_unreadable (the intent stays when it is after the call), inventory_changed, action_pending, action_foreign,
--   product_hold, input_hold, paused, no_pass, bad_phase, intent_refused, plus nav's pose and face codes; error: bad_ctx,
--   bad_args, bad_fuel, bad_clock, save_failed.
-- What a call does is judged by the slot deltas of the whole inventory: only the one certified slot may gain, only an item of the
-- species' cargo without components, and exactly what the core had listed; anything else (another slot, a loss, the fuel slot,
-- a different count) holds the post for a local review. The attempt and the cooldown are saved in the same write as the intent, so
-- a restart never sees a call without them; completion extends the cooldown from the time it was settled.
local util = require("turtle_lib.util")
local stream = require("turtle_lib.state_stream")
local automata = require("turtle_lib.automata")
local route = require("ranch.route")
local config = require("ranch.config")
local journal = require("ranch.journal")
local depot = require("ranch.depot")

local copy, isInt = util.copy, util.isInt
local ask = journal.ask
local TERMINATED = stream.TERMINATED
local FUEL_SLOT = journal.FUEL_SLOT

local M = {}

M.COOLDOWN_MS = 1000 -- one call per second at rate one
M.RATE = 1
M.PICKUP_RADIUS = 2
M.CENSUS_RADIUS = 4
M.MAX_ITEMS = 16 -- dropped stacks listed at one post
M.MAX_STACK = 64
M.MAX_ANIMALS = 64
M.MAX_MOVES = 1000
M.MAX_HEALTH = 1024
M.REGIONS = { A = true, B = true, nursery = true, holding = true, outside = true }
local SIDES = { "left", "right" }
local WEAK_TYPE, HUSBANDRY_TYPE = "weak_automata", "husbandry_automata"
local WEAK_METHODS = { "scanItems", "collectItems", "getConfiguration", "getFuelConsumptionRate" }
local HUSBANDRY_METHODS = { "searchAnimals", "getConfiguration" }

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

local function ok(code, detail) return result("ok", code, detail) end

local function saveFailed(j)
  return result("error", "save_failed", { why = j.faultWhy })
end

-- The parts of a Ctx, or nil, a bad_ctx Result. Read inside a protected call: a context that throws is no context.
local function open(ctx)
  local called, c = pcall(function()
    if type(ctx) ~= "table" then return nil end
    local cfg, sp, fixture, j, nv, deps = ctx.cfg, ctx.species, ctx.fixture, ctx.journal, ctx.nav, ctx.deps
    if type(cfg) ~= "table" or type(sp) ~= "table" or type(fixture) ~= "table" or type(j) ~= "table"
      or type(j.snap) ~= "table" or type(nv) ~= "table" or type(deps) ~= "table" or type(deps.turtle) ~= "table"
      or type(deps.peripheral) ~= "table" or type(deps.nowMs) ~= "function" then
      return nil
    end
    if not isInt(cfg.stations) or not isInt(cfg.fuelMargin) or type(sp.cargoIds) ~= "table" then return nil end
    local cargo = {}
    for _, id in ipairs(sp.cargoIds) do
      if type(id) ~= "string" then return nil end
      cargo[id] = true
    end
    if type(sp.animalId) ~= "string" then return nil end
    return { cfg = cfg, fixture = fixture, j = j, nav = nv, deps = deps, turtle = deps.turtle, ctx = ctx, cargo = cargo,
      animalId = sp.animalId }
  end)
  if not called then
    if c == TERMINATED then error(c, 0) end
    c = nil
  end
  if not c then return nil, result("error", "bad_ctx") end
  return c
end

local function clock(c)
  local now = ask(c.deps.nowMs)
  if isInt(now) and now >= 0 and now <= config.SAFE then return now end
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local Cores = {}
Cores.__index = Cores

function M.new(ctx)
  local c, bad = open(ctx)
  if not c then return nil, bad end
  return setmetatable({ ctx = ctx, info = {}, turned = false, latch = {}, proved = {} }, Cores)
end

---------------------------------------------------------------------------------------------- detection

local function sideOk(side) return side == "left" or side == "right" end

function Cores:refresh()
  local c = open(self.ctx)
  local list = {}
  for _, side in ipairs(SIDES) do
    local info = c and automata.detect(c.deps.peripheral, side) or nil
    -- a side that lost its core or shows another type is a new situation: what failed there is forgotten
    local old = self.info[side]
    if self.latch[side] and (not info or info.type ~= self.latch[side].type) then self.latch[side] = nil end
    if not info or (old and old.type ~= info.type) then self.proved[side] = nil end
    self.info[side] = info
    if info then list[#list + 1] = copy(info) end
  end
  return list
end

function Cores:invalidate(side)
  if sideOk(side) then
    self.info[side] = nil
    self.latch[side], self.proved[side] = nil, nil
  end
end

-- The first journaled turn with a known pose: a core can show its methods only after it, so detect again once.
function Cores:onTurn()
  if self.turned then return end
  local c = open(self.ctx)
  if not c or not c.j.snap.known then return end
  self.turned = true
  self:refresh()
end

local function hasAll(info, methods)
  for _, name in ipairs(methods) do
    if not info.methods[name] then return false end
  end
  return true
end

-- A core that failed (see `guarded`) stays LATCHED (excluded from selection, from the two-core count and from "active") until a
-- retry probe succeeds. Time only makes the side a retry candidate: M.RETRY_MS after the failure the next use of the core family
-- (liveCore, never status) makes ONE protected getConfiguration call on it; success clears the latch, failure latches again with
-- a fresh deadline and the reason it had (the AP text always says "disabled"). deps.nowMs is the clock; no clock, no probe.
M.RETRY_MS = 60000

local function latchOf(self, side) return self.latch[side] end

-- "active" when exactly one cached, unlatched core of `typeId` shows every method the use needs; "disabled" (the server says so)
-- or "unavailable" (a first call failed) when a latched core is all there is; else "fallback". Pure: no call, no latch change.
local function capability(self, enabled, typeId, methods)
  if enabled ~= true then return "fallback" end
  local found, n, reason = nil, 0, nil
  for _, side in ipairs(SIDES) do
    local info = self.info[side]
    if info and info.type == typeId then
      local l = latchOf(self, side)
      if l then
        if reason ~= "disabled" then reason = l.reason end
      else
        n = n + 1
        found = info
      end
    end
  end
  if n == 1 and hasAll(found, methods) then return "active" end
  if n == 0 and reason then return reason end
  return "fallback"
end

function Cores:status()
  local c = open(self.ctx)
  local cfg = c and c.cfg or {}
  local list = {}
  for _, side in ipairs(SIDES) do
    if self.info[side] then list[#list + 1] = copy(self.info[side]) end
  end
  return {
    census = capability(self, cfg.coreCensus, HUSBANDRY_TYPE, HUSBANDRY_METHODS),
    pickup = capability(self, cfg.corePickup, WEAK_TYPE, WEAK_METHODS),
    cores = list,
  }
end

function M.surplus(counts, keepAdults)
  if type(counts) ~= "table" or not isInt(counts.adults) or not isInt(keepAdults) then return nil end
  return math.max(0, counts.adults - keepAdults)
end

-- A failing core. A server-disabled automata core (AP 0.8.2a config enable*AutomataCore = false) still wraps as a peripheral with its
-- normal type and its full method list; every call throws "This peripheral is disabled, please contact server administrator ...".
-- The proxy relays every call unchanged (errors rethrown as they were; Terminated is never touched) and latches the SIDE: that text
-- as "disabled" at any time, any other error as "unavailable" when the core never answered a call since it was attached or
-- last tested. A latch stays until a retry probe (one per RETRY_MS, at the point of use in liveCore) succeeds, or the side's
-- core is detached or changes (refresh, invalidate). Latched sides are not used meanwhile; status() never probes.
local DISABLED_TEXT = "peripheral is disabled"

local function relay(self, side, typeId, ok, ...)
  if ok then
    -- (a success does not lift a latch: another method of the same core may still answer; the retry does)
    self.proved[side] = true
    return ...
  end
  local err = ...
  if err ~= TERMINATED then
    local why = type(err) == "string" and err:find(DISABLED_TEXT, 1, true) and "disabled" or (not self.proved[side] and "unavailable")
    if why then
      local c = open(self.ctx)
      local now = c and clock(c)
      self.latch[side] = { type = typeId, reason = why, retryAt = now and (now + M.RETRY_MS) or math.huge }
    end
  end
  error(err, 0)
end

local function guarded(self, side, typeId, core)
  return setmetatable({}, { __index = function(_, name)
    local f = core[name]
    if type(f) ~= "function" then return f end
    return function(...) return relay(self, side, typeId, pcall(f, ...)) end
  end })
end

-- The interaction radius a getConfiguration reply states, or nil when the reply is not a table with an integer radius in 0..64.
-- The one validity rule: the normal path (radiusOf) and the retry probe both use it.
local function radiusIn(conf)
  if type(conf) ~= "table" then return nil end
  local radius = conf.interactionRadius
  if isInt(radius) and radius >= 0 and radius <= 64 then return radius end
end

-- The configured interaction radius of a core, or nil.
local function radiusOf(core)
  return ask(function() return radiusIn(core.getConfiguration()) end)
end

-- The retry probe of a latched side whose deadline passed: one protected getConfiguration on the raw core. true when it answered
-- (the latch is gone); false when it failed or answered with a reply the normal path would reject (no table with a valid radius) or could not be tried (latched again with a fresh deadline and its reason).
local function probe(self, c, side, l)
  local now = clock(c)
  if not now or now < l.retryAt then return false end
  local raw = ask(c.deps.peripheral.wrap, side)
  local ok, err = false, nil
  if type(raw) == "table" then
    local called, reply = pcall(function() return raw.getConfiguration() end)
    if called and radiusIn(reply) ~= nil then ok = true elseif not called then err = reply end
  end
  if ok then
    self.latch[side] = nil
    self.proved[side] = true
    return true
  end
  if err == TERMINATED then error(err, 0) end
  local why = type(err) == "string" and err:find(DISABLED_TEXT, 1, true) and "disabled" or l.reason
  self.latch[side] = { type = l.type, reason = why, retryAt = now + M.RETRY_MS }
  return false
end

-- The one live core of exactly `typeId` (read now, never the cache), wrapped, with every method of `methods` a function:
-- core, side | nil, why (no_core | two_cores | no_methods).
local function liveCore(self, c, typeId, methods)
  local found, n, failed = nil, 0, nil
  for _, side in ipairs(SIDES) do
    local info = automata.detect(c.deps.peripheral, side)
    if info and info.type == typeId then
      local l = latchOf(self, side)
      if l and probe(self, c, side, l) then l = nil end
      l = latchOf(self, side)
      if l then
        if failed ~= "disabled" then failed = l.reason end
      else
        n = n + 1
        found = info
      end
    end
  end
  if n == 0 then return nil, failed or "no_core" end
  if n > 1 then return nil, "two_cores" end
  if not hasAll(found, methods) then return nil, "no_methods" end
  local core = ask(c.deps.peripheral.wrap, found.side)
  if type(core) ~= "table" then return nil, "no_core" end
  for _, name in ipairs(methods) do
    local f = ask(function() return core[name] end)
    if type(f) ~= "function" then return nil, "no_methods" end
  end
  return guarded(self, found.side, typeId, core), found.side
end

---------------------------------------------------------------------------------------------- census

-- The fixture's plan for this pose, plain: { covered, species, assign, front } or nil.
local function readPlan(c, pose)
  return ask(function()
    local plan = c.fixture.censusPlan(pose)
    if type(plan) ~= "table" then return nil end
    return { covered = plan.covered, species = plan.species, assign = plan.assign, front = plan.front }
  end)
end

local function unknown(why) return nil, result("wait", "census_unknown", { why = why }) end
local function censusOff(why) return nil, result("ok", "census_off", { why = why }) end

-- A settled, saved pose to map from: nil, or the blocked/error Result.
local function posed(c)
  local j = c.j
  if j:latched() then return saveFailed(j) end
  if not j.snap.known then return result("blocked", "unknown_pose") end
  if j.snap.pending then return result("blocked", "pending_recovery") end
end

-- One scan entry as a plain table, or nil: an id, a baby flag, a health above zero and a finite offset.
local function readAnimal(raw)
  if type(raw) ~= "table" then return nil end
  local uuid, id
  if type(raw.uuid) == "string" and raw.uuid ~= "" and #raw.uuid <= 64 then uuid = raw.uuid end
  if isInt(raw.id) then id = raw.id end
  if (not uuid and not id) or not config.validId(raw.name) or type(raw.baby) ~= "boolean" then return nil end
  if not finite(raw.health) or raw.health <= 0 or raw.health > M.MAX_HEALTH then return nil end
  if not finite(raw.x) or not finite(raw.y) or not finite(raw.z) then return nil end
  return { uuid = uuid, id = id, name = raw.name, baby = raw.baby, health = raw.health, x = raw.x, y = raw.y, z = raw.z }
end

function Cores:census()
  local c, bad = open(self.ctx)
  if not c then return nil, bad end
  if c.cfg.coreCensus ~= true then return censusOff("config") end
  local gate = posed(c)
  if gate then return nil, gate end
  local j = c.j
  j:drain()
  local plan = readPlan(c, copy(j.snap.pose))
  if not plan then return censusOff("no_plan") end
  if not config.validId(plan.species) or type(plan.assign) ~= "function" then return unknown("malformed") end
  local core, why = liveCore(self, c, HUSBANDRY_TYPE, HUSBANDRY_METHODS)
  if not core then return censusOff(why) end
  local side = why
  -- the module's species is locked: a plan that counts another one contradicts it
  if plan.species ~= c.animalId then return unknown("foreign") end
  if plan.covered ~= true then return unknown("uncovered") end
  local radius = radiusOf(core)
  if self.latch[side] then return censusOff(self.latch[side].reason) end
  if radius ~= M.CENSUS_RADIUS then return unknown("radius") end
  local list = ask(function() return core.searchAnimals() end)
  if self.latch[side] then return censusOff(self.latch[side].reason) end
  if list == nil then return unknown("lost") end
  if type(list) ~= "table" then return unknown("malformed") end
  local n = 0
  for key in pairs(list) do
    if not isInt(key) or key < 1 then return unknown("malformed") end
    n = n + 1
  end
  if n > M.MAX_ANIMALS then return unknown("unbounded") end
  local animals, seen = {}, {}
  for i = 1, n do
    local animal = ask(readAnimal, list[i])
    if not animal then return unknown("malformed") end
    -- one animal is one runtime id AND one uuid: either repeated is a contradiction, whatever the other row says
    local ikey, ukey = animal.id and ("i:" .. animal.id), animal.uuid and ("u:" .. animal.uuid)
    if (ikey and seen[ikey]) or (ukey and seen[ukey]) then return unknown("duplicate") end
    if ikey then seen[ikey] = true end
    if ukey then seen[ukey] = true end
    animals[i] = animal
  end
  local adults, young = 0, 0
  for _, animal in ipairs(animals) do
    -- only an observation the plan can place counts; one it cannot place may be inside the module
    local region = ask(plan.assign, { name = animal.name, baby = animal.baby, health = animal.health, x = animal.x, y = animal.y,
      z = animal.z, id = animal.id, uuid = animal.uuid })
    if type(region) ~= "string" or not M.REGIONS[region] then return unknown("ambiguous") end
    if region ~= "outside" then
      if animal.name ~= plan.species then return unknown("foreign") end
      if animal.baby then young = young + 1 else adults = adults + 1 end
    end
  end
  local now = clock(c)
  if not now then return nil, result("error", "bad_clock") end
  return { adults = adults, young = young, source = "husbandry", observedMs = now }, ok("counted", { amount = adults })
end

-- The animal in front of a breeder face, where the fixture's plan qualifies the ray at this pose.
function Cores:front(station)
  local c, bad = open(self.ctx)
  if not c then return nil, bad end
  if not isInt(station) or station < 1 or station > c.cfg.stations then return nil, result("error", "bad_args") end
  if c.cfg.coreCensus ~= true then return censusOff("config") end
  local faced = c.nav:verifyFace(station)
  if faced.kind ~= "ok" then return nil, faced end
  local plan = readPlan(c, copy(c.j.snap.pose))
  if not plan or plan.front ~= true or not config.validId(plan.species) then return censusOff("no_plan") end
  if plan.species ~= c.animalId then return unknown("foreign") end
  local core, why = liveCore(self, c, HUSBANDRY_TYPE, { "inspectAnimal" })
  if not core then return censusOff(why) end
  local side = why
  local called, raw = pcall(function() return core.inspectAnimal() end)
  if not called then
    if raw == TERMINATED then error(raw, 0) end
    if self.latch[side] then return censusOff(self.latch[side].reason) end
    return unknown("lost")
  end
  if raw == nil then return unknown("nothing") end
  local animal = ask(function()
    if type(raw) ~= "table" or not config.validId(raw.name) or type(raw.baby) ~= "boolean" or type(raw.inLove) ~= "boolean"
      or not finite(raw.health) or raw.health <= 0 or raw.health > M.MAX_HEALTH then
      return nil
    end
    return { name = raw.name, baby = raw.baby, inLove = raw.inLove }
  end)
  if not animal then return unknown("malformed") end
  if animal.name ~= plan.species then return unknown("foreign") end
  return { adult = not animal.baby, inLove = animal.inLove }, ok("observed")
end

---------------------------------------------------------------------------------------------- pickup

local function commit(c, patch)
  local r = c.j:commit(patch)
  if r.kind == "ok" then return nil end
  if r.code == "save_failed" then return r end
  return result("blocked", "intent_refused", r.detail)
end

local function holdAt(c, station)
  for _, entry in ipairs(c.j.snap.productHold or {}) do
    if entry.station == station then return true end
  end
  return false
end

-- A plain list of the stacks the core sees dropped, or nil, "malformed" | "unbounded": a list of 1..n tables with an id,
-- a count within one stack and the item's stack size, nothing else read.
local function readItems(raw)
  local called, out, why = pcall(function()
    if type(raw) ~= "table" then return nil, "malformed" end
    local n = 0
    for key in pairs(raw) do
      if not isInt(key) or key < 1 then return nil, "malformed" end
      n = n + 1
    end
    if n > M.MAX_ITEMS then return nil, "unbounded" end
    local list = {}
    for i = 1, n do
      local e = raw[i]
      if type(e) ~= "table" or not config.validId(e.name) or not isInt(e.count) or not isInt(e.maxStackSize)
        or e.maxStackSize > M.MAX_STACK or e.count < 1 or e.count > e.maxStackSize
        or (e.nbt ~= nil and (type(e.nbt) ~= "string" or #e.nbt > 200)) then
        return nil, "malformed"
      end
      list[i] = { name = e.name, count = e.count, nbt = e.nbt, maxStackSize = e.maxStackSize }
    end
    return list
  end)
  if not called then
    if out == TERMINATED then error(out, 0) end
    return nil, "malformed"
  end
  return out, why
end

-- Collecting is whole only for one kind of cargo whose units all fit one stack.
local function certify(c, station, items)
  local total, first = 0, items[1]
  for _, item in ipairs(items) do
    if item.nbt ~= nil or not c.cargo[item.name] then
      return result("blocked", "pickup_foreign", { station = station, itemId = item.name })
    end
  end
  for _, item in ipairs(items) do
    if item.name ~= first.name or item.maxStackSize ~= first.maxStackSize then
      return result("blocked", "pickup_mixed", { station = station })
    end
    total = total + item.count
  end
  if total > first.maxStackSize then return result("blocked", "pickup_unbounded", { station = station }) end
  return nil, { id = first.name, total = total }
end

local function hasEmptySlot(scan)
  for slot = 1, scan.size do
    if slot ~= FUEL_SLOT and scan.slots[slot] == nil and scan.empty[slot] then return true end
  end
  return false
end

-- The slot the fixture certifies: an empty non-fuel slot of this scan. nil, a Result otherwise.
local function certifiedSlot(c, station, items, scan)
  if not hasEmptySlot(scan) then return nil, result("wait", "inventory_full", { station = station }) end
  local plain = {}
  for i, item in ipairs(items) do plain[i] = { name = item.name, count = item.count, nbt = item.nbt } end
  local slot = ask(c.fixture.pickupSlot, station, plain, depot.plainScan(scan))
  if slot == nil then return nil, result("blocked", "pickup_unqualified", { station = station }) end
  -- scan.empty holds only proven empty slots of this scan: no other number can pass it
  if not isInt(slot) or slot == FUEL_SLOT or not scan.empty[slot] then
    return nil, result("blocked", "fixture_fault", { station = station })
  end
  return slot
end

-- Radius two and rate one, from the core itself: nil, or the blocked Result.
local function qualify(station, core)
  local radius = radiusOf(core)
  local rate = ask(function() return core.getFuelConsumptionRate() end)
  if radius == nil or not isInt(rate) then return result("blocked", "core_unreadable", { station = station }) end
  if radius ~= M.PICKUP_RADIUS then return result("blocked", "radius_unqualified", { station = station, amount = radius }) end
  if rate ~= M.RATE then return result("blocked", "rate_changed", { station = station, amount = rate }) end
end

-- The last look at the slot: empty now (the detailed query, nothing between it and the call).
local function slotEmpty(c, slot)
  return c.turtle.getItemDetail(slot, true) == nil
end

-- What the slot deltas of one pickup say, from the saved baseline and the inventory now: { gain, id, unexpected }. nil when the
-- inventory cannot be compared. Only the certified slot may gain, and only cargo without components; any loss, any gain
-- elsewhere (the fuel slot included) is unexpected.
local function reading(c, action, after)
  local d = depot.slotDeltas(action.before, after)
  if not d then return nil end
  local R = { gain = 0, unexpected = false }
  for slot, gain in pairs(d.gain) do
    if slot == action.slot and gain.nbt == nil and c.cargo[gain.name] then
      R.gain, R.id = gain.count, gain.name
    else
      R.unexpected = true
    end
  end
  for _ in pairs(d.loss) do R.unexpected = true end
  return R
end

local function whySanitized(text)
  if type(text) ~= "string" then return nil end
  local clean = text:gsub("[^%w%s%p]", "?")
  return clean:sub(1, 60)
end

-- The Result and the stop/hold of one settled call. call = nil at recovery (what the call said and listed is lost), else
-- { guard = the Result of a refusal that stopped the call, ret1, ret2 (what a call that returned said; nil when it threw), expected }.
local function cargoVerdict(R, station, call)
  local detail = { station = station, amount = R.gain, itemId = R.id }
  local held = result("blocked", "pickup_unexpected", detail)
  if R.unexpected then return held, true end
  if not call then
    -- what the call said is lost: a gain is settled, no gain is not (it may never have landed, or landed and taken nothing)
    if R.gain > 0 then return ok("settled", detail), false end
    return result("blocked", "pickup_uncertain", { station = station, amount = 0 }), false, true
  end
  if call.guard then
    if R.gain > 0 then return held, true end
    return call.guard, false
  end
  -- a call may take fewer units than all it listed and still answer true (it stops early, stack by stack): a gain of the listed
  -- identity within the listed total is a normal partial pickup; any other gain is held
  if R.gain > 0 then
    if R.id == call.expected.id and R.gain <= call.expected.total then return ok("picked_up", detail), false end
    return held, true
  end
  if call.ret1 ~= true then
    if call.ret2 == "Nothing to take" then return ok("nothing_to_take", { station = station, amount = 0 }), false, true end
    local why = whySanitized(call.ret2)
    if why and why ~= "" then return result("wait", "pickup_refused", { station = station, why = why }), false end
  end
  return result("blocked", "pickup_uncertain", { station = station, amount = 0 }), false, true
end

-- The cargo verdict first (what came, which a hold must record whatever else happened), then the drift flag of the core: a core
-- whose radius or rate differs after the call from what was qualified before it makes the outcome uncertain and closes the visit,
-- the hold (if the cargo asks for one) and the observed gain stay.
local function verdict(R, station, call)
  local r, hold, stop = cargoVerdict(R, station, call)
  if call and call.drift then
    return result("blocked", "pickup_uncertain", { station = station, amount = R.gain, itemId = R.id }), hold, true
  end
  return r, hold, stop
end

-- Reads the inventory (after the drain) and settles the saved pickup intent in one write: the intent is cleared, the cooldown
-- extended from now, the visit closed and the post held when the outcome asks for it. Returns Result, gain.
local function settle(c, call)
  local snap = c.j.snap
  local action = copy(snap.action)
  local after, unreadable = depot.readScan(c.ctx)
  if not after then return unreadable, 0 end
  local R = reading(c, action, after)
  if not R then return result("blocked", "inventory_unreadable"), 0 end
  local station = action.station
  local r, hold, stop = verdict(R, station, call)
  local patch = { action = journal.CLEAR }
  local now = clock(c)
  if now then patch.weakNextMs = math.min(config.SAFE, math.max(snap.weakNextMs or 0, now + M.COOLDOWN_MS)) end
  if hold or stop then
    local pass = copy(snap.pass)
    pass.pickup = { station = station, calls = journal.MAX_PICKUP_CALLS }
    patch.pass = pass
  end
  if hold then
    patch.productHold = journal.withHolds(snap.productHold, station, { "pickup_unexpected" })
    patch.lastResult = { kind = r.kind, code = r.code, detail = copy(r.detail) }
  end
  if snap.reanchored then
    patch.reanchored = journal.CLEAR
    patch.phase = "dock"
  end
  local failed = commit(c, patch)
  if failed then return failed, R.gain end
  return r, R.gain
end

function Cores:pickup(station, remainingPlainMoves)
  local c, bad = open(self.ctx)
  if not c then return bad, 0 end
  if not isInt(station) or station < 1 or station > c.cfg.stations or not isInt(remainingPlainMoves)
    or remainingPlainMoves < 0 or remainingPlainMoves > M.MAX_MOVES then
    return result("error", "bad_args"), 0
  end
  local j = c.j
  local snap = j.snap
  if j:latched() then return saveFailed(j), 0 end
  if snap.action ~= nil then return result("blocked", "action_pending", { station = snap.action.station }), 0 end
  if snap.paused then return result("blocked", "paused"), 0 end
  local off = function(why) return ok("pickup_off", { station = station, why = why }), 0 end
  if c.cfg.corePickup ~= true then return off("config") end
  if type(c.fixture.pickupSlot) ~= "function" or type(c.fixture.settlePickup) ~= "function" then return off("fixture") end
  local pass = snap.pass
  if pass == nil or pass.kind ~= "product" or pass.post ~= station then return result("blocked", "no_pass", { station = station }), 0 end
  if not snap.known then return result("blocked", "unknown_pose"), 0 end
  if snap.pending then return result("blocked", "pending_recovery"), 0 end
  if snap.phase ~= "work" then return result("blocked", "bad_phase", { station = station }), 0 end
  if holdAt(c, station) then return result("blocked", "product_hold", { station = station }), 0 end
  if snap.inputHold ~= nil then return result("blocked", "input_hold", { slots = copy(snap.inputHold.slots) }), 0 end
  local used = pass.pickup and pass.pickup.station == station and pass.pickup.calls or 0
  if used >= journal.MAX_PICKUP_CALLS then return ok("pickup_done", { station = station, amount = used }), 0 end
  local core, side = liveCore(self, c, WEAK_TYPE, WEAK_METHODS)
  if not core then return off(side) end
  local unqualified = qualify(station, core)
  if self.latch[side] then return off(self.latch[side].reason) end
  if unqualified then return unqualified, 0 end
  local now = clock(c)
  if not now then return result("error", "bad_clock"), 0 end
  if snap.weakNextMs ~= nil and now < snap.weakNextMs then
    return result("wait", "pickup_cooldown", { station = station, amount = snap.weakNextMs - now }), 0
  end
  -- the world: the face first (it drains), then the inventory, then the fuel
  local faced = c.nav:verifyFace(station)
  if faced.kind ~= "ok" then return faced, 0 end
  local scan, unreadable = depot.readScan(c.ctx)
  if not scan then return unreadable, 0 end
  local fuel = ask(c.turtle.getFuelLevel)
  local need = 1 + remainingPlainMoves + route.returnMoves(station) + c.cfg.fuelMargin
  if fuel ~= "unlimited" then
    if not isInt(fuel) then return result("error", "bad_fuel"), 0 end
    if fuel < need then return result("wait", "need_fuel", { station = station, amount = need }), 0 end
  end
  local items, why = readItems(ask(function() return core.scanItems() end))
  if not items then
    if why == "unbounded" then return result("blocked", "pickup_unbounded", { station = station }), 0 end
    return result("blocked", "core_unreadable", { station = station }), 0
  end
  if #items == 0 then return ok("nothing_to_take", { station = station, amount = 0 }), 0 end
  local refused, expected = certify(c, station, items)
  if refused then return refused, 0 end
  local slot, missing = certifiedSlot(c, station, items, scan)
  if not slot then return missing, 0 end

  -- the intent: the attempt, the cooldown and the call are one write, nothing else is saved before it
  local nextPass = copy(pass)
  nextPass.pickup = { station = station, calls = used + 1 }
  local action = { kind = "pickup", station = station, side = side, slot = slot, before = depot.plainScan(scan) }
  -- (eligible means now >= weakNextMs, so the new second always starts later than the saved one)
  local failed = commit(c, { action = action, pass = nextPass, weakNextMs = math.min(config.SAFE, now + M.COOLDOWN_MS) })
  if failed then return failed, 0 end

  -- the last look before the call. Everything that yields comes first (the face, the core's type, the selection, the detailed
  -- slot look); the very last guards are the core's radius and rate and then the fuel (turtle.getFuelLevel does not yield), with
  -- nothing in between and the one call right after. The core's own read is the last peripheral call: its tick is the accepted
  -- window, and what a change in it costs shows in the fuel spent, which is reconciled below.
  local chosen = ask(c.turtle.getSelectedSlot)
  local guard, ret1, ret2, called, threw, fuelBefore
  local again = c.nav:verifyFace(station)
  if again.kind ~= "ok" then
    guard = again
  else
    local ran, err = pcall(function()
      local info = automata.detect(c.deps.peripheral, side)
      if not info or info.type ~= WEAK_TYPE or not info.methods.collectItems then
        guard = result("blocked", "core_changed", { station = station, side = side })
        return
      end
      c.turtle.select(slot)
      if not slotEmpty(c, slot) then
        guard = result("blocked", "inventory_changed", { station = station })
        return
      end
      local drifted = qualify(station, core)
      if drifted then
        guard = drifted
        return
      end
      if fuel ~= "unlimited" then
        local now3 = c.turtle.getFuelLevel()
        if not isInt(now3) or now3 < need then
          guard = result("wait", "need_fuel", { station = station, amount = need })
          return
        end
        fuelBefore = now3
      end
      called = true
      ret1, ret2 = core.collectItems()
    end)
    if not ran then
      if err == TERMINATED then error(err, 0) end
      threw = true
    end
    -- a look that failed before the call was made stopped it
    if not called and not guard then guard = result("blocked", "inventory_changed", { station = station }) end
  end
  -- the core resolves the SELECTED slot when it stores the item: the certified slot stays selected until the call is over
  local function restore()
    if isInt(chosen) then ask(c.turtle.select, chosen) end
  end
  local call = { guard = guard, expected = expected }
  if called then
    -- a call that returned the core's own answer is over; one that threw, or answered nothing usable, may still be queued
    local clean = not threw and (ret1 == true or ((ret1 == nil or ret1 == false) and type(ret2) == "string"))
    if clean then
      call.ret1, call.ret2 = ret1, ret2
    elseif ask(c.fixture.settlePickup, side) ~= true then
      return result("blocked", "pickup_unsettled", { station = station, side = side }), 0
    end
  end
  if called then
    -- the core after the call: one call costs one fuel at rate one, and the radius and rate are what they were qualified as. A
    -- change inside the call (its tick is the accepted window) is uncertain; with unlimited fuel the rate read is the only evidence.
    local fuelAfter = ask(c.turtle.getFuelLevel)
    if fuelBefore and isInt(fuelAfter) and fuelBefore - fuelAfter > M.RATE then call.drift = true end
    if qualify(station, core) then call.drift = true end
  end
  restore()
  return settle(c, call)
end

-- A restart (or a failed settlement) leaves the intent: settled from the live inventory once the fixture proves the core's
-- queue drained, never replayed.
function Cores:recover()
  local c, bad = open(self.ctx)
  if not c then return bad, 0 end
  if c.j:latched() then return saveFailed(c.j), 0 end
  local action = c.j.snap.action
  if action == nil then return ok("none"), 0 end
  if action.kind ~= "pickup" then return result("blocked", "action_foreign", { station = action.station }), 0 end
  if ask(c.fixture.settlePickup, action.side) ~= true then
    return result("blocked", "pickup_unsettled", { station = action.station, side = action.side }), 0
  end
  return settle(c, nil)
end

return M
