-- crop_farm.cores: optional Advanced Peripherals cores. Detection first (the primary type of the two
-- upgrade sides and the methods they really expose, read again just before any use), then the two
-- opt-in actions of a regular Weak core: bone meal on an unripe age crop (extras.beforeCut) and pickup of
-- dropped items after a cut (extras.afterCut). Facts: docs/advanced-peripherals-automata.md.
-- Everything here is optional: any doubt (no core, a missing method, a rate other than 1, no spare fuel,
-- a malformed answer, a missing qualification rule) is a plain `ok`, and the plain visit goes on. A hook
-- never answers `done`: that word belongs to the visit.
-- A charged call is journaled first (Snapshot.action = { kind = "weak", ... } plus the attempt budget of
-- the visit, one save) and is NEVER replayed: after a restart `recover` lets the deployment's settle
-- routine land whatever was queued, then clears the action; if the routine cannot say so, the visit is held
-- (wait, core_unsettled). Outcomes are read from the live inventory and cell, never from the call's answer.
-- Window note: in CC:Tweaked a peripheral call and a detailed getItemDetail yield one tick, so a check
-- cannot be made atomic with the call that follows it; the last look (the ray, or the empty slot) comes
-- immediately before the call with no yielding call in between, and the outcome is inspected afterwards.
-- Order of every charged call: (1) the yielding reads first (adapter type, methods and rate, the ray or the
-- scan, the crop, the arrival bound); (2) the core read again after the last of them; (3) only non-yielding
-- checks last (the selected slot and its item without detail, the fuel level, the cooldown clock);
-- (4) the save and the call, with no yielding call anywhere after (3). The ray is the last yielding read, so the
-- core is read before it, never after (a stale ray is worse than an unread rate).
-- qualification (deployment-owned, every part optional; a missing part disables only its own action):
--   aim(ctx, site, info) -> { pitch, yaw? }   verified overhead aim for bone meal on this crop
--   pickupFits(items, scan, slot) -> boolean  the whole-insertion guarantee for this site and pack
--   arrivalBound(items, scan, slot) -> n      the most items that can still enter the pickup range between the
--                                             scan and the collection; the scanned kinds plus n must fit the
--                                             slot's real room (a partial merge duplicates items)
--   settle() -> boolean                       true once queued AP work has landed (needed by both)
-- Results: { kind, code?, detail? } as in the plan.
local util = require("turtle_lib.util")
local inventory = require("turtle_lib.inventory")
local profiles = require("crop_farm.profiles")
local routeMod = require("crop_farm.route")
local journal = require("crop_farm.journal")
local config = require("crop_farm.config")
local depot = require("crop_farm.depot")
local visitMod = require("crop_farm.visit")

local isInt, copy = util.isInt, util.copy
local result, failOf = depot.shared.result, depot.shared.failOf
local FUEL_SLOT = config.FUEL_SLOT
local CRUISE_Y, LOWER_Y = routeMod.CRUISE_Y, routeMod.LOWER_Y

local M = {}

-- Upgrade sides of a turtle; the primary peripheral type names the core.
M.SIDES = { "left", "right" }
M.FAMILY = {
  weak_automata = "weak", overpowered_weak_automata = "weak",
  end_automata = "endCore", overpowered_end_automata = "endCore",
  husbandry_automata = "husbandry", overpowered_husbandry_automata = "husbandry",
}
M.BONE_MEAL = "minecraft:bone_meal"
-- Verified cooldowns (real milliseconds) of useOnBlock and of the item pickup, and the fuel of one call at rate 1.
M.COOLDOWN_MS = { bone_meal = 5000, pickup = 1000 }
M.COST = 1
local MAX_ITEMS = 64 -- a scan above this is not trusted
local MAX_STACK = 99
local UNSEEN_MAX = 1 -- an unseen kind's stack limit is unknown: only one item of it may still arrive
local REQUIRED = {
  bone_meal = { "getFuelConsumptionRate", "lookAtBlock", "useOnBlock" },
  pickup = { "getFuelConsumptionRate", "scanItems", "collectItems" },
}

-- A call into a peripheral or the turtle that may throw: ok, a, b; a termination is never swallowed.
local function protect(fn, ...)
  local ok, a, b = pcall(fn, ...)
  if not ok and a == "Terminated" then error(a, 0) end
  return ok, a, b
end

local function finite(n) return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge end

local function positive(n) return profiles.safeInt(n) and n >= 1 end

local function ok() return result("ok") end

-- ---------------------------------------------------------------------------------------------
-- Entry

local Cores = {}
Cores.__index = Cores

-- ctx = { deps, config, profile, route, journal, nav } as everywhere. nil, why for anything missing.
function M.new(ctx, qualification)
  if type(ctx) ~= "table" or type(ctx.deps) ~= "table" or type(ctx.config) ~= "table" or type(ctx.profile) ~= "table"
    or type(ctx.journal) ~= "table" or type(ctx.journal.data) ~= "table" or type(ctx.journal.route) ~= "table"
    or type(ctx.nav) ~= "table" or type(ctx.nav.verifyDock) ~= "function" or type(ctx.nav.atHome) ~= "function" then
    return nil, "cores: needs the context"
  end
  local t, p = ctx.deps.turtle, ctx.deps.peripheral
  if type(t) ~= "table" or type(p) ~= "table" then return nil, "cores: needs deps.turtle and deps.peripheral" end
  for _, name in ipairs({ "getType", "getMethods", "wrap" }) do
    if type(p[name]) ~= "function" then return nil, "cores: peripheral." .. name end
  end
  for _, name in ipairs({ "getFuelLevel", "select", "getItemCount", "getItemDetail", "inspectDown" }) do
    if type(t[name]) ~= "function" then return nil, "cores: turtle." .. name end
  end
  if qualification ~= nil and type(qualification) ~= "table" then return nil, "cores: qualification" end
  return setmetatable({ ctx = ctx, j = ctx.journal, t = t, p = p, q = qualification or {}, last = {},
    sides = { left = {}, right = {} } }, Cores)
end

-- ---------------------------------------------------------------------------------------------
-- Detection

-- The server's word for a core it has switched off (Advanced Peripherals DisabledPeripheral; probe 2026-12-11,
-- docs/advanced-peripherals-automata.md): the type and the method list stay, every call raises this text.
M.DISABLED_TEXT = "peripheral is disabled"

local function isDisabledError(err) return type(err) == "string" and err:find(M.DISABLED_TEXT, 1, true) ~= nil end

-- Is the core on `side` switched off? One cheap call decides: peripheralDisabled() when the wrapped object has it
-- (true means disabled), else getFuelConsumptionRate(). The server's error text is the signal; any other error
-- (a transient failure) or answer is no verdict, so the core stays usable and the later checks judge it.
function Cores:disabled(side)
  local wrapped, obj = protect(self.p.wrap, side)
  if not wrapped or type(obj) ~= "table" then return false end
  local fn = obj.peripheralDisabled
  if type(fn) == "function" then
    local called, r = protect(fn)
    return called and r == true or (not called and isDisabledError(r))
  end
  fn = obj.getFuelConsumptionRate
  if type(fn) ~= "function" then return false end
  local called, r = protect(fn)
  return not called and isDisabledError(r)
end

-- The recognized core on one side as it answers right now, or nil (a side that is hidden answers nothing).
-- disabled = true: the server switched it off; it is shown, never driven.
function Cores:probe(side)
  local called, primary = protect(self.p.getType, side)
  local family = called and type(primary) == "string" and M.FAMILY[primary]
  if family then
    return { side = side, primary = primary, family = family, disabled = self:disabled(side) or nil }
  end
  return nil
end

-- The cores seen so far by family. A second core of one family makes that family ambiguous. A disabled core
-- is no usable core: it is listed apart (`disabled`) and never counts as found or ambiguous.
function Cores:known()
  local found, ambiguous, disabled = {}, {}, {}
  for _, side in ipairs(M.SIDES) do
    local info = self.sides[side].seen
    if info and info.disabled then
      disabled[info.family] = disabled[info.family] or info
    elseif info then
      if found[info.family] then ambiguous[info.family] = true else found[info.family] = info end
    end
  end
  return { found = found, ambiguous = ambiguous, disabled = disabled }
end

-- The dock marker check, as a turn that really happened: a turtle that already faces the marker needs no
-- turn for the check, so it is turned away and back (journaled by nav) before the sides count as turned.
function Cores:dockTurn()
  local nav = self.ctx.nav
  local before = self.j.data.pose.f
  local r = nav:verifyDock()
  if r.kind ~= "ok" or before ~= journal.MARKER_FACING then return r end
  local away = nav:faceDock((before + 1) % 4)
  if away.kind ~= "ok" then return away end
  local back = nav:faceDock(before)
  if back.kind ~= "ok" then return back end
  return r
end

-- Look for cores, each side on its own. The sides are hidden until the turtle has turned once, so a side
-- that shows nothing is final only after a turn made here (a verified dock turn toward the marker and
-- back, journaled by nav) since it was last invalidated; a core on the other side proves nothing about
-- it. Away from home the answer waits for a turn the pass makes anyway: a core that was hidden then
-- shows. A pose that is not settled defers everything.
function Cores:discover(allowDockTurn)
  local j = self.j
  if j.latched then return result("error", "save_failed") end
  local d = j.data
  if not d.known or d.pending then return result("ok", "deferred") end
  local open = {}
  for _, side in ipairs(M.SIDES) do
    if not self.sides[side].final then open[#open + 1] = side end
  end
  if #open == 0 then return result("ok", "cached", { view = self:view() }) end
  local rest, news = {}, false
  for _, side in ipairs(open) do
    local st = self.sides[side]
    local info = self:probe(side)
    if info then
      st.seen, st.final, news = info, true, true
    elseif st.turned then
      st.final = true
    else
      rest[#rest + 1] = side
    end
  end
  if #rest > 0 then
    if allowDockTurn ~= true or not self.ctx.nav:atHome() then
      -- A core that showed on its own (a turn made for other reasons) is usable; the quiet side waits.
      return result("ok", news and "observed" or "deferred", { view = self:view() })
    end
    local r = self:dockTurn()
    if r.kind ~= "ok" then return r end
    for _, side in ipairs(rest) do
      local st = self.sides[side]
      st.turned = true
      st.seen, st.final = self:probe(side), true
    end
  end
  return result("ok", "observed", { view = self:view() })
end

-- An attach or detach event on `side`: what was known of that side is void and it is hidden again until
-- a turn. The other side keeps its answer.
function Cores:invalidate(side)
  if side ~= "left" and side ~= "right" then return false end
  self.sides[side] = {}
  return true
end

-- { weak?, endCore?, husbandry?, disabled? }: the primary type of each recognized core, overpowered ones
-- included. disabled = { [family] = true } names the families whose only cores are switched off by the server.
function Cores:view()
  local out = {}
  local known = self:known()
  for family, info in pairs(known.found) do out[family] = info.primary end
  for family, info in pairs(known.disabled) do
    if not known.found[family] then
      out[family] = info.primary
      out.disabled = out.disabled or {}
      out.disabled[family] = true
    end
  end
  return out
end

-- The regular Weak core as it answers right now, with the methods an op needs and fuel rate 1; nil for
-- anything else (an overpowered core is displayed, never driven).
function Cores:adapter(op)
  local known = self:known()
  local info = known.found.weak
  if not info or info.primary ~= "weak_automata" or known.ambiguous.weak then return nil end
  local p = self.p
  local called, primary = protect(p.getType, info.side)
  if not called or primary ~= info.primary then return nil end
  local listed, list = protect(p.getMethods, info.side)
  if not listed or type(list) ~= "table" then return nil end
  local have = {}
  for i, name in ipairs(list) do
    if i > 256 then break end
    if type(name) == "string" then have[name] = true end
  end
  local wrapped, obj = protect(p.wrap, info.side)
  if not wrapped or type(obj) ~= "table" then return nil end
  for _, name in ipairs(REQUIRED[op]) do
    if not have[name] or type(obj[name]) ~= "function" then return nil end
  end
  local read, rate = protect(obj.getFuelConsumptionRate)
  if not read or rate ~= 1 then return nil end
  return obj
end

-- ---------------------------------------------------------------------------------------------
-- Guards shared by both actions

-- The environment of a hook call, or nil: the journal settled on this very visit with no repair or
-- other action in the way that this module does not own.
function Cores:gate(site)
  local j = self.j
  local d = j.data
  if j.latched or not d.known or d.pending or d.leg ~= nil or d.phase ~= "visit" or d.resume ~= nil then return nil end
  if type(site) ~= "table" or not isInt(site.index) then return nil end
  local cs = j.route.sites[site.index]
  if not cs or cs.cell ~= d.cell or d.nextVisit ~= cs.index then return nil end
  return { j = j, d = d, t = self.t, profile = self.ctx.profile, cfg = self.ctx.config, site = cs }
end

function Cores:now()
  local f = self.ctx.deps.nowMs
  if type(f) ~= "function" then return nil end
  local called, v = protect(f)
  if called and isInt(v) and v >= 0 and v <= journal.MAX_MS then return v end
  return nil
end

-- Inside the verified cooldown of this call, by our own clock; no clock means the core's own answer decides.
function Cores:cooling(op)
  local last, now = self.last[op], self:now()
  return last ~= nil and now ~= nil and (now - last) < M.COOLDOWN_MS[op]
end

-- The vertical moves of this visit that are still ahead: a column visit at cruise may still go down and
-- come back up (2), one below cruise only comes up (1), and a spent one has none.
local function verticalPending(env)
  if env.profile.family ~= "column" then return 0 end
  if env.d.pose.y < CRUISE_Y then return 1 end
  if env.d.substep == "finish" or env.d.substep == "leave" then return 0 end
  return 2
end

-- Fuel above the plain work that is left from the cell the turtle stands on (the walk on to the last
-- site, the full way home, the vertical work still pending, the margin) and this call's own cost.
function Cores:fuelOk(env)
  local called, fuel = protect(env.t.getFuelLevel)
  if not called then return false end
  if fuel == "unlimited" then return true end
  if not profiles.safeInt(fuel) then return false end
  local need = routeMod.fuelNeeded(env.j.route, env.profile, env.d.cell, env.d.nextVisit, env.cfg.fuelMargin,
    verticalPending(env))
  if not need then return false end
  return fuel >= need + M.COST
end

local function budgetOf(d, visit)
  local b = d.budget
  if b and b.visit == visit then return copy(b) end
  return { visit = visit, bone = 0, crop = 0, fruit = 0, third = 0, second = 0 }
end

-- Saves the action together with the budget that counts it (and, for an age crop's pickup, moves the
-- replant intent into the resume). Returns bad, skip: a save that failed is the result that stops (the
-- journal latched); a journal that merely refuses the snapshot is no reason to stop the plain visit, so the
-- optional action is skipped (nothing was saved, nothing was issued).
function Cores:begin(env, action, budget)
  local patch = { action = action, budget = budget }
  if action.op == "pickup" and env.profile.family == "age" then
    patch.resume = { visit = action.visit, substep = env.d.substep, action = copy(env.d.action) }
  end
  local saved, why = env.j:commit(patch)
  if saved then return nil, false end
  if why == "save_failed" or why == "latched" then return failOf(why), false end
  return nil, true
end

-- Clears the optional action. At the visit the crop intent that waited in the resume is the action
-- again; after a re-anchor it keeps waiting there for its visit. `done` (a pickup) also records that this
-- cut's optional pickup is finished, in the same save, so the plain visit never repeats it.
function Cores:clear(env, a, done)
  local d = env.j.data
  local patch = { action = false }
  if d.phase == "visit" and d.resume ~= nil and d.resume.action ~= nil then
    patch.action = copy(d.resume.action)
    patch.resume = false
  end
  if done and a.op == "pickup" and d.budget ~= nil and d.budget.visit == a.visit then
    patch.budget = copy(d.budget)
    patch.budget[a.layer] = journal.WEAK_LIMITS.pickup
  end
  local saved, why = env.j:commit(patch)
  if not saved then return failOf(why) end
  return nil
end

-- The deployment's own word that queued AP work has landed.
function Cores:settled()
  local f = self.q.settle
  if type(f) ~= "function" then return false end
  local called, r = protect(f)
  return called and r == true
end

local function unsettled(a) return result("wait", "core_unsettled", { op = a.op, visit = a.visit }) end

-- After a charged call: nothing further is read from its answer. A raise leaves the queue unknown, so it
-- is settled first. Returns nil when the action is cleared, else the result that holds or stops.
function Cores:finish(env, action, called, done)
  if not called and not self:settled() then return unsettled(action) end
  return self:clear(env, action, done)
end

-- ---------------------------------------------------------------------------------------------
-- Bone meal

local function cleanAim(a)
  if type(a) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(a) do
    if (k ~= "pitch" and k ~= "yaw") or not finite(v) then return nil end
    out[k] = v
  end
  if out.pitch == nil or out.pitch < -90 or out.pitch > 90 then return nil end
  if out.yaw ~= nil and (out.yaw < -180 or out.yaw > 180) then return nil end
  return out
end

-- The crop cell below the turtle, as it reads right now: unripe (age below the mature age), or why not.
local function cellKind(env)
  local called, found, detail = protect(env.t.inspectDown)
  if not called or found ~= true or type(detail) ~= "table" or detail.name ~= env.profile.blockId then return "other" end
  local age = type(detail.state) == "table" and detail.state.age
  if not isInt(age) or age < 0 or age > env.profile.matureAge then return "other" end
  return age < env.profile.matureAge and "unripe" or "mature"
end

-- The lowest slot below the fuel slot that holds plain bone meal, as the slot itself reads it.
local function boneMealSlot(env)
  for i = 1, FUEL_SLOT - 1 do
    local counted, n = protect(env.t.getItemCount, i)
    if not counted or not isInt(n) then return nil end
    if n > 0 then
      local read, detail = protect(env.t.getItemDetail, i)
      if read and type(detail) == "table" and detail.name == M.BONE_MEAL and detail.nbt == nil
        and positive(detail.count) then
        return i
      end
    end
  end
  return nil
end

-- Does the ray hit the crop cell directly below the turtle (the hit point inside that cell)?
local function hitsCell(hit, blockId)
  if type(hit) ~= "table" or hit.name ~= blockId then return false end
  if not finite(hit.x) or not finite(hit.y) or not finite(hit.z) then return false end
  return math.abs(hit.x) <= 0.5 and math.abs(hit.z) <= 0.5 and hit.y >= -1.5 and hit.y <= -0.5
end

-- Non-yielding: the selected slot is `slot` and still holds the item (read without detail).
function Cores:holds(slot, name)
  local t = self.t
  if type(t.getSelectedSlot) ~= "function" then return false end
  local sel, now = protect(t.getSelectedSlot)
  if not sel or now ~= slot then return false end
  local read, detail = protect(t.getItemDetail, slot, false)
  return read and type(detail) == "table" and detail.name == name and positive(detail.count)
end

function Cores:boneMeal(site, info)
  local env = self:gate(site)
  if not env then return ok() end
  local d, profile, q = env.d, env.profile, self.q
  if env.cfg.coreBoneMeal ~= true or profile.family ~= "age" or d.action ~= nil or d.substep ~= "check"
    or d.pose.y ~= CRUISE_Y or type(q.aim) ~= "function" or type(q.settle) ~= "function" then
    return ok()
  end
  local budget = budgetOf(d, env.site.index)
  if budget.bone >= journal.WEAK_LIMITS.bone_meal or self:cooling("bone_meal") or not self:fuelOk(env) then return ok() end
  if not self:known().found.weak then return ok() end
  -- The cell now: a crop that ripened, vanished or changed since the visit looked is the visit's to read again.
  local kind = cellKind(env)
  if kind ~= "unripe" then return result("continue") end
  local asked, aimRaw = protect(q.aim, self.ctx, env.site, type(info) == "table" and copy(info) or {})
  local aim = asked and cleanAim(aimRaw)
  if not aim then return ok() end
  local adapter = self:adapter("bone_meal")
  if not adapter then return ok() end
  local slot = boneMealSlot(env)
  if not slot then return ok() end
  local picked, selected = protect(env.t.select, slot)
  if not picked or selected ~= true then return ok() end
  local read, held = protect(env.t.getItemDetail, slot)
  if not read or type(held) ~= "table" or held.name ~= M.BONE_MEAL or held.nbt ~= nil or not positive(held.count) then
    return ok()
  end
  if cellKind(env) ~= "unripe" then return result("continue") end
  -- The core read again, then the ray: the ray is the last yielding step.
  adapter = self:adapter("bone_meal")
  if not adapter then return ok() end
  local looked, hit = protect(adapter.lookAtBlock, aim)
  if not looked or not hitsCell(hit, profile.blockId) then return ok() end
  -- Non-yielding checks last: the clock, the fuel, the selected slot and what it holds.
  local stamp = self:now()
  if self:cooling("bone_meal") or not self:fuelOk(env) or not self:holds(slot, M.BONE_MEAL) then return ok() end
  budget.bone = budget.bone + 1
  local action = { kind = "weak", op = "bone_meal", visit = env.site.index, layer = "crop", slot = slot }
  local bad, skip = self:begin(env, action, budget)
  if bad then return bad end
  if skip then return ok() end
  self.last.bone_meal = stamp
  local called = protect(adapter.useOnBlock, aim)
  bad = self:finish(env, action, called)
  if bad then return bad end
  return result("continue") -- the visit reads the cell again
end

-- ---------------------------------------------------------------------------------------------
-- Pickup

-- The scanned drops as clean { name, count, maxStackSize, nbt? } entries, or nil for anything not exactly a
-- short, dense list of whole entries.
local function cleanItems(list)
  if type(list) ~= "table" then return nil end
  local n = 0
  for k in pairs(list) do
    n = n + 1
    if not isInt(k) or k < 1 or n > MAX_ITEMS then return nil end
  end
  local out = {}
  for i = 1, n do
    local e = list[i]
    if type(e) ~= "table" or not profiles.validId(e.name) or not positive(e.count) or not positive(e.maxStackSize)
      or e.maxStackSize > MAX_STACK or (e.nbt ~= nil and (type(e.nbt) ~= "string" or #e.nbt > 200)) then
      return nil
    end
    out[i] = { name = e.name, count = e.count, maxStackSize = e.maxStackSize, nbt = e.nbt }
  end
  return out
end

local function kindKey(name, nbt) return name .. "|" .. tostring(nbt) end

-- Whole insertion: whichever kind lands in the empty slot first, everything of that kind in range must
-- fit one stack, so no merge can be partial (the duplication the reference warns of). nil when it cannot.
local function wholeKinds(items)
  local kinds = {}
  for _, e in ipairs(items) do
    local k = kindKey(e.name, e.nbt)
    local row = kinds[k]
    if row then
      if row.limit ~= e.maxStackSize then return nil end
      row.total = row.total + e.count
    else
      kinds[k] = { total = e.count, limit = e.maxStackSize }
    end
  end
  for _, row in pairs(kinds) do
    if row.total > row.limit then return nil end
  end
  return kinds
end

local function emptySlot(env)
  for i = 1, FUEL_SLOT - 1 do
    local counted, n = protect(env.t.getItemCount, i)
    if not counted or not isInt(n) then return nil end
    if n == 0 then return i end
  end
  return nil
end

-- What the slot holds after the call: the count taken, and whether it is something the scan did not
-- announce (kept aboard either way).
local function observeSlot(env, slot, kinds)
  local counted, n = protect(env.t.getItemCount, slot)
  if not counted or not isInt(n) then return 0, true end
  if n == 0 then return 0, false end
  local read, detail = protect(env.t.getItemDetail, slot)
  if not read or type(detail) ~= "table" or type(detail.name) ~= "string" or not positive(detail.count) then
    return n, true
  end
  local row = kinds[kindKey(detail.name, detail.nbt)]
  return detail.count, not (row and detail.count <= row.total)
end

-- One pickup attempt. Returns result|nil, again.
function Cores:pickupOnce(site, layer)
  local env = self:gate(site)
  if not env then return nil, false end
  local d, profile, q = env.d, env.profile, self.q
  local lay = journal.CROP_LAYERS[layer]
  if env.cfg.corePickup ~= "all" or not lay or lay.family ~= profile.family or type(q.pickupFits) ~= "function"
    or type(q.arrivalBound) ~= "function" or type(q.settle) ~= "function" or d.substep ~= journal.WEAK_SUBSTEP[layer]
    or d.pose.y ~= (layer == "second" and LOWER_Y or CRUISE_Y) then
    return nil, false
  end
  if profile.family == "age" then
    if d.action == nil or d.action.kind ~= "plant_pending" or d.action.visit ~= env.site.index then return nil, false end
  elseif d.action ~= nil then
    return nil, false
  end
  local budget = budgetOf(d, env.site.index)
  if budget[layer] >= journal.WEAK_LIMITS.pickup or self:cooling("pickup") or not self:fuelOk(env) then return nil, false end
  if not self:known().found.weak then return nil, false end
  local slot = emptySlot(env)
  if not slot then return nil, false end
  local adapter = self:adapter("pickup")
  if not adapter then return nil, false end
  local scanned, list = protect(adapter.scanItems)
  local items = scanned and cleanItems(list)
  if not items or #items == 0 then return nil, false end
  local kinds = wholeKinds(items)
  if not kinds then return nil, false end
  local packed, pack = protect(inventory.scan, env.t)
  if not packed or type(pack) ~= "table" then return nil, false end
  local fitted, fits = protect(q.pickupFits, copy(items), copy(pack), slot)
  if not fitted or fits ~= true then return nil, false end
  -- A same-kind arrival between the scan and the collection must still fit the slot's real room.
  local bounded, bound = protect(q.arrivalBound, copy(items), copy(pack), slot)
  if not bounded or not profiles.safeInt(bound) or bound < 0 then return nil, false end
  local spaced, space = protect(env.t.getItemSpace, slot)
  if not spaced or not isInt(space) or space < 1 then return nil, false end
  -- Whatever arrives, of any kind, must not be split by a merge: an unseen kind has no known stack limit,
  -- so the bound allows one item at most, and each scanned kind plus the bound fits its own limit and the
  -- slot's real room.
  if bound > UNSEEN_MAX then return nil, false end
  for _, row in pairs(kinds) do
    if row.total + bound > math.min(row.limit, space) then return nil, false end
  end
  -- The core read again as the last yielding step; then only non-yielding checks.
  adapter = self:adapter("pickup")
  if not adapter then return nil, false end
  local stamp = self:now()
  if self:cooling("pickup") or not self:fuelOk(env) then return nil, false end
  local picked, selected = protect(env.t.select, slot)
  if not picked or selected ~= true then return nil, false end
  local counted, n = protect(env.t.getItemCount, slot)
  if not counted or n ~= 0 then return nil, false end
  budget[layer] = budget[layer] + 1
  local action = { kind = "weak", op = "pickup", visit = env.site.index, layer = layer, slot = slot }
  local bad, skip = self:begin(env, action, budget)
  if bad then return bad, false end
  if skip then return nil, false end
  self.last.pickup = stamp
  local called, a = protect(adapter.collectItems)
  if not called then
    bad = self:finish(env, action, false, true)
    return bad, false
  end
  local taken, unexpected = observeSlot(env, slot, kinds)
  local again = a == true and taken > 0 and not unexpected
  bad = self:finish(env, action, true, not again)
  if bad then return bad, false end
  return nil, again
end

-- ---------------------------------------------------------------------------------------------
-- Extras and recovery

-- extras.beforeCut(ctx, site, info) for an unripe age crop; extras.afterCut(ctx, site, layer) after a cut.
-- Both answer ok or continue, or the hold or error of a save that failed or a call that could not be settled.
function Cores:extras()
  return {
    beforeCut = function(_, site, info) return self:boneMeal(site, info) end,
    afterCut = function(_, site, layer)
      -- At most the verified number of attempts per cut.
      for _ = 1, journal.WEAK_LIMITS.pickup do
        local r, again = self:pickupOnce(site, layer)
        if r then return r end
        if not again then break end
      end
      return ok()
    end,
  }
end

-- After a restart: settle an outstanding optional action (never replay it) and give the crop intent back.
function Cores:recover()
  local j = self.j
  if j.latched then return result("error", "save_failed") end
  local d = j.data
  local a = d.action
  if a == nil or a.kind ~= "weak" then return ok() end
  if not d.known then return result("error", "pose_unknown") end
  if d.pending then return result("error", "pending_recovery") end
  if not self:settled() then return unsettled(a) end
  -- Queued turtle work lands before anything is read, and the cell or slot is read once from the live
  -- world; a read that fails keeps the hold (the outcome is not known, so nothing is cleared).
  j:drain()
  local env = { j = j, d = d, t = self.t, profile = self.ctx.profile, cfg = self.ctx.config }
  local read
  if a.op == "bone_meal" then
    -- at the dock the crop cannot be read; at the visit the reply is classified exactly as the visit does
    read = d.phase ~= "visit"
    if not read then
      local called, found, detail = protect(self.t.inspectDown)
      read = called and visitMod.classify({ profile = self.ctx.profile, nav = self.ctx.nav }, found, detail).kind ~= "unclear"
    end
  else
    local counted, n = protect(self.t.getItemCount, a.slot)
    read = counted and isInt(n)
  end
  if not read then return result("wait", "core_unread", { op = a.op, visit = a.visit }) end
  -- The interrupted cut's optional pickup is finished: the visit goes on without another collection.
  local bad = self:clear(env, a, true)
  if bad then return bad end
  return result("ok", "settled", { op = a.op })
end

return M
