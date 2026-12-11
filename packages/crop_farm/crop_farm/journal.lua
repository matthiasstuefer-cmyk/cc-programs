-- crop_farm.journal: the one persisted snapshot of the farm (/.crop_farm.dat) on top of
-- turtle_lib.pose. The snapshot holds the pose fields (known, pose, pending), the locked crop and
-- geometry, the dock check, the pass cursor (phase, cell, nextVisit, substep), the intended step
-- (leg), the tagged crop action and the timers. Everything read from disk is validated against
-- the route regenerated from the config before it is trusted: a damaged, future or foreign file
-- is kept untouched and reported, never repaired or guessed.
-- Every journaled primitive is announced first as a leg { step, purpose }: with the pose, the leg
-- and the cursor on disk, a crash between any two saves still shows both endpoints of the step.
-- A failed save latches the journal: no further change is accepted until open() loads the disk again.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local state = require("turtle_lib.state")
local profiles = require("crop_farm.profiles")
local routeMod = require("crop_farm.route")
local config = require("crop_farm.config")

local copy, isInt, samePose = util.copy, util.isInt, util.samePose

local M = {}

M.PATH = "/.crop_farm.dat"
M.VERSION = 1
-- Timestamps are UTC epoch milliseconds, far above profiles.SAFE_INT; the serializer stays exact
-- up to 14 digits.
M.MAX_MS = 99999999999999
-- Facing (dock frame) in which the turtle at home looks at the dock marker, to its left.
M.MARKER_FACING = 3
M.PHASES = { home = true, outbound = true, visit = true, returning = true }
M.SUBSTEPS = { check = true, top = true, lower = true, bottom = true, raise = true, leave = true, finish = true }
M.PURPOSES = { outbound = true, returning = true, visit = true, dock = true }
-- Tagged crop actions: kind -> validate(action, ctx, snapshot) -> boolean. Later tasks register their
-- kinds; a saved action of a kind nobody registered is refused. The dock kinds are below.
M.ACTIONS = {}

local function set(...)
  local out = {}
  for i = 1, select("#", ...) do out[(select(i, ...))] = true end
  return out
end

local TOP = set("v", "known", "pose", "pending", "locked", "dockVerified", "phase", "cell", "nextVisit",
  "substep", "leg", "action", "resume", "budget", "lastOutcome", "lastPassMs", "nextPassMs", "drySinceMs",
  "passSawMature", "paused", "pausing", "supply")
local PATCHABLE = set("dockVerified", "phase", "cell", "nextVisit", "substep", "leg", "action", "resume", "budget",
  "lastOutcome", "lastPassMs", "nextPassMs", "drySinceMs", "passSawMature", "paused", "pausing", "supply")
local BOOLEAN = set("known", "dockVerified", "passSawMature", "paused")
local OPS = set("forward", "up", "down", "turnLeft", "turnRight")
local VERTICAL = set("up", "down")
local HOME = { x = 0, y = 0, z = 0, f = 0 }

local function exact(t, allowed)
  if type(t) ~= "table" then return false end
  for k in pairs(t) do
    if type(k) ~= "string" or not allowed[k] then return false end
  end
  return true
end

local function deepEqual(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not deepEqual(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function replace(dst, src)
  for k in pairs(dst) do dst[k] = nil end
  for k, v in pairs(src) do dst[k] = v end
end

-- ---------------------------------------------------------------------------------------------
-- Dock actions (written by crop_farm.depot). Snapshot.action:
--   { kind = "transfer", op = "deliver" | "top_up" | "refuel", slot, id, count, before, nbt? }
--     chest (deliver, required): the delivery chest's total of the item, read just before the drop.
--     unconfirmed (deliver, true or absent): items left the turtle but the chest did not grow; the
--       receipt holds every dock operation until the operator clears it.
--     before: the source slot's count (deliver, refuel) or a Scan { size, free, slots } of the turtle
--     (top_up). The action is saved before the turtle call; live counts settle it afterwards.
--   { kind = "input_cleanup", slot, id, nbt?, base, more? }
--     unexpected arrivals kept aboard until the operator removes them; nothing is delivered meanwhile.
--     base: the count the slot held before the draw; more: the same entry for every other affected slot.
-- Both are only valid while the turtle is (or may be) at the dock cell. Validators answer true or
-- false and never echo an id.

M.TURTLE_SLOTS = 16
local TURTLE_SLOTS = M.TURTLE_SLOTS
local TRANSFER_OPS = set("deliver", "top_up", "refuel")

local function slotNo(v) return isInt(v) and v >= 1 and v <= TURTLE_SLOTS end

local function validNbt(v)
  return v == nil or (type(v) == "string" and #v >= 1 and #v <= 128 and string.find(v, "^[%w_%-%.:]+$") ~= nil)
end

M.validNbt = validNbt

local function positive(n) return profiles.safeInt(n) and n >= 1 end

local function inList(list, id)
  if type(list) ~= "table" then return false end
  for _, v in ipairs(list) do
    if v == id then return true end
  end
  return false
end

-- A turtle Scan as persisted: exactly size, free and the occupied slots, which must account for
-- every slot (an unreadable occupied slot never makes a valid scan).
local function validScan(s)
  if not exact(s, set("size", "free", "slots")) or s.size ~= TURTLE_SLOTS or type(s.slots) ~= "table" then
    return false
  end
  local n = 0
  for k, item in pairs(s.slots) do
    if not slotNo(k) or not exact(item, set("name", "count", "nbt")) or not profiles.validId(item.name)
      or not positive(item.count) or not validNbt(item.nbt) then
      return false
    end
    n = n + 1
  end
  return isInt(s.free) and s.free == s.size - n
end

local function atDockCell(d)
  return not d.known or (d.cell == 1 and d.pose.x == 0 and d.pose.y == 0 and d.pose.z == 0)
end

M.ACTIONS.transfer = function(a, ctx, d)
  if not exact(a, set("kind", "op", "slot", "id", "count", "before", "nbt", "chest", "unconfirmed")) or not TRANSFER_OPS[a.op]
    or not slotNo(a.slot) or not profiles.validId(a.id) or not validNbt(a.nbt) or not positive(a.count)
    or not atDockCell(d) then
    return false
  end
  local cfg, profile = ctx.cfg, ctx.profile
  -- chest: the delivery chest's total of this item before the drop (deliver only, required there).
  if (a.op == "deliver") ~= (a.chest ~= nil) or (a.chest ~= nil and not (profiles.safeInt(a.chest) and a.chest >= 0)) then
    return false
  end
  if a.unconfirmed ~= nil and (a.op ~= "deliver" or a.unconfirmed ~= true) then return false end
  if a.op == "refuel" then
    return a.slot == config.FUEL_SLOT and a.nbt == nil and inList(cfg.fuelItems, a.id)
      and positive(a.before) and a.before >= a.count
  end
  if a.slot == config.FUEL_SLOT or a.nbt ~= nil then return false end
  if a.op == "deliver" then
    return (profile.outputIds[a.id] == true or a.id == profile.seedId)
      and positive(a.before) and a.before >= a.count
  end
  -- top_up: seed stock from the seed-only chest into one slot.
  if profile.seedId == nil or a.id ~= profile.seedId or cfg.collector ~= "seed_only" or not validScan(a.before) then
    return false
  end
  local held = a.before.slots[a.slot]
  return held == nil or (held.name == a.id and held.nbt == nil)
end

local function cleanupFields(e)
  return slotNo(e.slot) and profiles.validId(e.id) and validNbt(e.nbt) and profiles.safeInt(e.base) and e.base >= 0
end

M.ACTIONS.input_cleanup = function(a, _, d)
  if not exact(a, set("kind", "slot", "id", "nbt", "base", "more")) or not cleanupFields(a) or not atDockCell(d) then
    return false
  end
  if a.more == nil then return true end
  if not profiles.isList(a.more) or #a.more < 1 or #a.more > TURTLE_SLOTS - 1 then return false end
  local seen = { [a.slot] = true }
  for _, e in ipairs(a.more) do
    if not exact(e, set("slot", "id", "nbt", "base")) or not cleanupFields(e) or seen[e.slot] then return false end
    seen[e.slot] = true
  end
  return true
end

-- ---------------------------------------------------------------------------------------------
-- Crop actions (written by crop_farm.visit). Snapshot.action:
--   { kind = "harvest", visit, layer, id, age?, seedBefore? }
--     a cut saved before the dig. layer: crop (age crops, with age = the registered mature age),
--     fruit, third or second (columns). seedBefore (age crops only): the pack before the cut, as a Scan
--     of slot identity and counts, so the planting item that arrived with the cut can be found.
--   { kind = "plant_pending", visit, id, seedBefore? }
--     an empty crop cell of an age crop that must be replanted (saved before the first placement).
-- Valid in Snapshot.action only while the visit is under way: the cursor is on that visit and its
-- cell, and the substep is the one the layer is cut in. While a dock operation or travel takes
-- precedence the same table lives in resume.action, validated against resume.visit and
-- resume.substep; at most one crop action exists at a time, and a dock action may sit beside it.
-- The validators answer true or false and never echo an id.

M.CROP_KINDS = set("harvest", "plant_pending")
-- layer -> the profile family it belongs to and the substep it is cut in.
local CROP_LAYERS = {
  crop = { family = "age", substep = "top" },
  fruit = { family = "fruit", substep = "top" },
  third = { family = "column", substep = "top" },
  second = { family = "column", substep = "bottom" },
}

M.CROP_LAYERS = CROP_LAYERS

-- The shape and meaning of a crop action for `visit` at `substep`, wherever it is stored.
local function cropAction(a, ctx, visit, substep)
  if type(a) ~= "table" then return false end
  local plant = a.kind == "plant_pending"
  if not plant and a.kind ~= "harvest" then return false end
  local allowed = plant and set("kind", "visit", "id", "seedBefore") or set("kind", "visit", "layer", "id", "age", "seedBefore")
  if not exact(a, allowed) then return false end
  local profile = ctx.profile
  if not isInt(a.visit) or a.visit < 1 or a.visit > #ctx.route.sites or a.visit ~= visit then return false end
  if not profiles.validId(a.id) or a.id ~= profile.blockId then return false end
  if a.seedBefore ~= nil and not validScan(a.seedBefore) then return false end
  if plant then return profile.family == "age" and profile.seedId ~= nil and substep == "finish" end
  local layer = CROP_LAYERS[a.layer]
  if not layer or layer.family ~= profile.family or substep ~= layer.substep then return false end
  if profile.family == "age" then return profiles.safeInt(a.age) and a.age == profile.matureAge end
  return a.age == nil and a.seedBefore == nil
end

local function atVisit(ctx, d, a)
  local site = ctx.route.sites[a.visit]
  return d.phase == "visit" and site ~= nil and d.cell == site.cell
end

M.ACTIONS.harvest = function(a, ctx, d)
  return cropAction(a, ctx, d.nextVisit, d.substep) and atVisit(ctx, d, a)
end

M.ACTIONS.plant_pending = M.ACTIONS.harvest

-- ---------------------------------------------------------------------------------------------
-- Optional core actions (written by crop_farm.cores). Snapshot.action:
--   { kind = "weak", op = "bone_meal" | "pickup", visit, layer, slot }
--     a charged call of the Weak core, saved before it is issued. bone_meal: layer crop, substep check.
--     pickup: the layer just cut, in the substep the cut left (crop and fruit: finish; third: lower;
--     second: raise). slot: the selected slot (never the fuel slot). The call is never replayed; a restart
--     settles it (cores.recover). An age crop's replant intent waits in resume.action while a pickup is
--     outstanding and returns to the action field when it is cleared; every other case has no resume.
--     Carried form: a dock re-anchor never drops an unsettled weak action. It stays in the action field with
--     phase home, the dock pose and cell 1, beside a resume that names its visit and substep (and, for an age
--     crop, the replant intent); no leg is accepted until cores.recover clears it.
--   Snapshot.budget = { visit, bone, crop, fruit, third, second }: the attempts already made at one visit
--     (bone meal once, pickup twice per layer). It is saved in the same write as the action it counts, so a
--     restart can never grant a fresh allowance, and it ends with the visit (crop_farm.visit clears it). A
--     budget of another visit is simply not this visit's allowance.
-- The validators answer true or false and never echo an id.

M.WEAK_OPS = set("bone_meal", "pickup")
M.WEAK_LIMITS = { bone_meal = 1, pickup = 2 }
-- layer -> the substep a pickup after that cut waits in.
local WEAK_SUBSTEP = { crop = "finish", fruit = "finish", third = "lower", second = "raise" }
M.WEAK_SUBSTEP = WEAK_SUBSTEP
local BUDGET_KEYS = set("visit", "bone", "crop", "fruit", "third", "second")

local function validBudget(b, ctx)
  if not exact(b, BUDGET_KEYS) or not isInt(b.visit) or b.visit < 1 or b.visit > #ctx.route.sites then return false end
  if not isInt(b.bone) or b.bone < 0 or b.bone > M.WEAK_LIMITS.bone_meal then return false end
  for layer in pairs(WEAK_SUBSTEP) do
    if not isInt(b[layer]) or b[layer] < 0 or b[layer] > M.WEAK_LIMITS.pickup then return false end
  end
  return true
end

-- The weak action is the optional call itself: the cursor must be on that visit's cell, the pose settled
-- at the station the layer is cut from, and the budget must already count it.
local function validWeak(a, ctx, d)
  if not exact(a, set("kind", "op", "visit", "layer", "slot")) or not M.WEAK_OPS[a.op] or not slotNo(a.slot)
    or a.slot == config.FUEL_SLOT or not isInt(a.visit) or a.visit < 1 or a.visit > #ctx.route.sites
    or a.visit ~= d.nextVisit or type(a.layer) ~= "string" then
    return false
  end
  local site = ctx.route.sites[a.visit]
  if not d.known or d.pending or d.leg then return false end
  -- Live: at the visit's cell. Carried: a dock re-anchor moved the turtle home while the call was still
  -- unsettled; the action stays (it is never dropped unsettled) beside the resume that names its visit.
  local live = d.phase == "visit" and d.cell == site.cell
  local carried = d.phase == "home" and d.cell == 1 and samePose(d.pose, HOME)
  if not live and not carried then return false end
  local b = d.budget
  if not b or b.visit ~= a.visit then return false end
  local profile = ctx.profile
  local r = d.resume
  if a.op == "bone_meal" then
    if not (a.layer == "crop" and profile.family == "age" and b.bone >= 1 and d.substep == "check") then return false end
    if live then return r == nil and d.pose.y == routeMod.CRUISE_Y end
    return r ~= nil and r.visit == a.visit and r.substep == "check" and r.action == nil
  end
  local layer = CROP_LAYERS[a.layer]
  if not layer or layer.family ~= profile.family or d.substep ~= WEAK_SUBSTEP[a.layer] or b[a.layer] < 1 then
    return false
  end
  if live and d.pose.y ~= (a.layer == "second" and routeMod.LOWER_Y or routeMod.CRUISE_Y) then return false end
  if profile.family == "age" then
    return r ~= nil and r.visit == a.visit and r.action ~= nil and r.action.kind == "plant_pending"
  end
  if live then return r == nil end
  return r ~= nil and r.visit == a.visit and r.substep == d.substep and r.action == nil
end

M.ACTIONS.weak = validWeak

-- ---------------------------------------------------------------------------------------------
-- Route shape

local SHAPES = setmetatable({}, { __mode = "k" })

local function shapeOf(route)
  local shape = SHAPES[route]
  if shape then return shape end
  shape = { site = {} }
  for _, site in ipairs(route.sites) do shape.site[site.cell] = true end
  SHAPES[route] = shape
  return shape
end

local function atCell(route, cell, p)
  local c = route.cells[cell]
  return c ~= nil and c.x == p.x and c.z == p.z
end

-- y at a cruise cell: cruise level, or the lowered visit level of a column visit cell.
local function yOk(route, cell, y)
  if y == routeMod.CRUISE_Y then return true end
  return y == routeMod.LOWER_Y and route.family == "column" and shapeOf(route).site[cell] == true
end

local function cleanPose(p)
  if not exact(p, set("x", "y", "z", "f")) or not pose.validPose(p) then return nil end
  if not profiles.safeInt(p.x) or not profiles.safeInt(p.y) or not profiles.safeInt(p.z) then return nil end
  return { x = p.x, y = p.y, z = p.z, f = p.f }
end

-- A step of the compiled route: its cell is the cruise index after the step (a turn or vertical
-- step stays in its cell). Returns a clean copy, or nil, why.
function M.legalStep(route, step)
  if type(route) ~= "table" or type(route.cells) ~= "table" then return nil, "no route" end
  if not exact(step, set("op", "from", "to", "cell")) or not OPS[step.op] then return nil, "step: not a step" end
  local from, to = cleanPose(step.from), cleanPose(step.to)
  if not from or not to or not isInt(step.cell) or step.cell < 1 or step.cell > #route.cells then
    return nil, "step: malformed"
  end
  if not samePose(to, pose.nextPose(from, step.op)) then return nil, "step: ends elsewhere than its op" end
  local cell, op = step.cell, step.op
  if pose.TURNS[op] then
    if not atCell(route, cell, from) or not yOk(route, cell, from.y) then return nil, "step: turn off the route" end
  elseif op == "forward" then
    if from.y ~= routeMod.CRUISE_Y or to.y ~= routeMod.CRUISE_Y or not atCell(route, cell, to)
      or not (atCell(route, cell - 1, from) or atCell(route, cell + 1, from)) then
      return nil, "step: move off the route"
    end
  else
    local v = routeMod.vertical(route, cell, op, from.f)
    if not v or not samePose(v.from, from) or not samePose(v.to, to) then return nil, "step: vertical off the route" end
  end
  return { op = op, from = from, to = to, cell = cell }
end

local function cleanLeg(route, leg)
  if not exact(leg, set("step", "purpose")) or not M.PURPOSES[leg.purpose] then return nil, "leg: malformed" end
  local step, why = M.legalStep(route, leg.step)
  if not step then return nil, "leg: " .. why end
  return { step = step, purpose = leg.purpose }
end

-- ---------------------------------------------------------------------------------------------
-- Frames

-- Route-frame pose for a pose read from F3 (world coordinates), given the dock. nil, why when
-- the pose is malformed. Route forward is VEC[0] and route right VEC[1]; the dock faces dock.f.
function M.routePose(dock, actual)
  local p = cleanPose(actual)
  if not p then return nil, "pose: x, y, z and f must be whole numbers, f 0 to 3" end
  local fwd, right = util.VEC[dock.f], util.VEC[(dock.f + 1) % 4]
  local dx, dz = p.x - dock.x, p.z - dock.z
  return { x = dx * right.x + dz * right.z, y = p.y - dock.y,
    z = 0 - (dx * fwd.x + dz * fwd.z), f = (p.f - dock.f) % 4 }
end

-- The F3 (world) pose of a route-frame pose: the inverse of routePose, for showing the operator where a
-- candidate pose is. nil, why when the pose is malformed.
function M.worldPose(dock, p)
  local clean = cleanPose(p)
  if not clean then return nil, "pose: x, y, z and f must be whole numbers, f 0 to 3" end
  local fwd, right = util.VEC[dock.f], util.VEC[(dock.f + 1) % 4]
  return { x = dock.x + (0 - clean.z) * fwd.x + clean.x * right.x, y = dock.y + clean.y,
    z = dock.z + (0 - clean.z) * fwd.z + clean.x * right.z, f = (clean.f + dock.f) % 4 }
end

-- ---------------------------------------------------------------------------------------------
-- Snapshot

local function lockedFor(cfg, route)
  local dock = cfg.dock
  return {
    crop = cfg.crop,
    geometry = { length = cfg.length, rows = cfg.rows,
      dock = { x = dock.x, y = dock.y, z = dock.z, f = dock.f, markerId = dock.markerId } },
    fingerprint = route.fingerprint,
  }
end

-- The snapshot of a fresh farm: at home, nothing verified, pass not started.
function M.initial(cfg, route)
  return {
    v = M.VERSION, known = true, pose = copy(HOME),
    locked = lockedFor(cfg, route),
    dockVerified = false, phase = "home", cell = 1, nextVisit = 1, substep = "check",
    passSawMature = false, paused = false,
  }
end

local function validMs(n)
  return isInt(n) and n >= 0 and n <= M.MAX_MS
end

local function substepOk(ctx, s)
  if not M.SUBSTEPS[s] then return false end
  return ctx.route.family == "column" or not (s == "lower" or s == "bottom" or s == "raise" or s == "leave")
end

local function validFuel(v)
  return v == nil or v == "unlimited" or (profiles.safeInt(v) and v >= 0)
end

local function cleanPending(p)
  if not exact(p, set("op", "from", "fuelBefore")) or not OPS[p.op] then return nil end
  local from = cleanPose(p.from)
  if not from or not validFuel(p.fuelBefore) then return nil end
  if pose.TURNS[p.op] and p.fuelBefore ~= nil then return nil end
  return { op = p.op, from = from, fuelBefore = p.fuelBefore }
end

local function fail(code, why) return nil, code, why end

-- The cursor and the pose must agree: where the turtle is, where it is going and the leg that
-- links them. Both endpoints of a leg are legal, because a crash can fall between two saves.
local function cursorOk(ctx, d)
  local route = ctx.route
  local leg = d.leg
  if d.known then
    local p = d.pose
    if d.pending then
      return leg ~= nil and leg.step.op == d.pending.op and samePose(leg.step.from, d.pending.from)
        and samePose(p, d.pending.from) and atCell(route, d.cell, p) and yOk(route, d.cell, p.y)
    end
    if leg and samePose(p, leg.step.to) then
      return atCell(route, d.cell, leg.step.from) and yOk(route, d.cell, leg.step.from.y)
    end
    if leg and not samePose(p, leg.step.from) then return false end
    return atCell(route, d.cell, p) and yOk(route, d.cell, p.y)
  end
  if leg then return atCell(route, d.cell, leg.step.from) or atCell(route, d.cell, leg.step.to) end
  return true
end

-- Clean snapshot, or nil, code, why. Codes: "future" (a newer schema), "locked" (another crop,
-- geometry or route), "invalid". Reasons name fields only, never raw ids.
local function validate(raw, ctx)
  if type(raw) ~= "table" then return fail("invalid", "not a table") end
  if isInt(raw.v) and raw.v > M.VERSION then return fail("future", "newer version") end
  if raw.v ~= M.VERSION then return fail("invalid", "unsupported version") end
  if not exact(raw, TOP) then return fail("invalid", "unknown field") end
  if not deepEqual(raw.locked, ctx.locked) then return fail("locked", "another crop, size, dock or route") end
  local route = ctx.route
  local d = { v = M.VERSION, locked = copy(ctx.locked) }

  if type(raw.known) ~= "boolean" then return fail("invalid", "known: true or false") end
  d.known = raw.known
  if raw.known then
    d.pose = cleanPose(raw.pose)
    if not d.pose then return fail("invalid", "pose: malformed") end
  elseif raw.pose ~= nil then
    return fail("invalid", "pose: present while unknown")
  end
  if raw.pending ~= nil then
    if not raw.known then return fail("invalid", "pending: present while unknown") end
    d.pending = cleanPending(raw.pending)
    if not d.pending then return fail("invalid", "pending: malformed") end
  end
  for _, key in ipairs({ "dockVerified", "passSawMature", "paused" }) do
    if type(raw[key]) ~= "boolean" then return fail("invalid", key .. ": true or false") end
    d[key] = raw[key]
  end
  if not M.PHASES[raw.phase] then return fail("invalid", "phase: unknown") end
  d.phase = raw.phase
  if not isInt(raw.cell) or raw.cell < 1 or raw.cell > #route.cells then return fail("invalid", "cell: out of range") end
  d.cell = raw.cell
  if not isInt(raw.nextVisit) or raw.nextVisit < 1 or raw.nextVisit > #route.sites + 1 then
    return fail("invalid", "nextVisit: out of range")
  end
  d.nextVisit = raw.nextVisit
  if not substepOk(ctx, raw.substep) then return fail("invalid", "substep: unknown") end
  d.substep = raw.substep

  if raw.leg ~= nil then
    local why
    d.leg, why = cleanLeg(route, raw.leg)
    if not d.leg then return fail("invalid", why) end
  end
  if raw.resume ~= nil then
    local r = raw.resume
    if not exact(r, set("visit", "substep", "action")) or not isInt(r.visit) or r.visit < 1 or r.visit > #route.sites
      or not substepOk(ctx, r.substep) then
      return fail("invalid", "resume: malformed")
    end
    d.resume = { visit = r.visit, substep = r.substep }
    -- A crop repair kept while a dock operation or travel takes precedence: the same checks, against
    -- the resume's own visit and substep.
    if r.action ~= nil then
      if not (type(r.action) == "table" and M.CROP_KINDS[r.action.kind]
        and cropAction(r.action, ctx, r.visit, r.substep)) then
        return fail("invalid", "resume: not a valid saved crop action")
      end
      d.resume.action = copy(r.action)
    end
  end
  if raw.budget ~= nil then
    if not validBudget(raw.budget, ctx) then return fail("invalid", "budget: malformed") end
    d.budget = copy(raw.budget)
  end
  if raw.action ~= nil then
    local action = raw.action
    local check = type(action) == "table" and type(action.kind) == "string" and M.ACTIONS[action.kind]
    if check then
      for k in pairs(action) do
        if type(k) ~= "string" then check = nil end
      end
    end
    if not check or check(action, ctx, d) ~= true then return fail("invalid", "action: not a valid saved action") end
    d.action = copy(action)
  end
  if d.resume and d.resume.action and d.action and M.CROP_KINDS[d.action.kind] then
    return fail("invalid", "action: a second crop repair")
  end
  if raw.lastOutcome ~= nil then
    if type(raw.lastOutcome) ~= "string" or #raw.lastOutcome > 40 or not string.find(raw.lastOutcome, "^[a-z_]+$") then
      return fail("invalid", "lastOutcome: malformed")
    end
    d.lastOutcome = raw.lastOutcome
  end
  for _, key in ipairs({ "lastPassMs", "nextPassMs", "drySinceMs" }) do
    if raw[key] ~= nil then
      if not validMs(raw[key]) then return fail("invalid", key .. ": out of range") end
      d[key] = raw[key]
    end
  end

  -- A pause asked for while the turtle is away: it stops at the dock when it gets there.
  if raw.pausing ~= nil then
    if raw.pausing ~= true then return fail("invalid", "pausing: true or absent") end
    d.pausing = true
  end
  -- What the last dock visit saw (to judge whether a trip home can help) and the need a trip was already
  -- made for, so a restart neither forgets the evidence nor repeats the trip.
  if raw.supply ~= nil then
    local sp = raw.supply
    if type(sp) ~= "table" or not exact(sp, set("delivery", "seed", "fuel", "tried")) then
      return fail("invalid", "supply: malformed")
    end
    local clean = {}
    if sp.delivery ~= nil then
      if sp.delivery ~= "ok" and sp.delivery ~= "full" and sp.delivery ~= "none" then return fail("invalid", "supply: delivery") end
      clean.delivery = sp.delivery
    end
    if sp.seed ~= nil then
      if sp.seed ~= "available" and sp.seed ~= "none" then return fail("invalid", "supply: seed") end
      clean.seed = sp.seed
    end
    if sp.fuel ~= nil then
      if not profiles.safeInt(sp.fuel) or sp.fuel < 0 then return fail("invalid", "supply: fuel") end
      clean.fuel = sp.fuel
    end
    if sp.tried ~= nil then
      if type(sp.tried) ~= "string" or #sp.tried > 60 or not string.find(sp.tried, "^[%w_|%-]+$") then
        return fail("invalid", "supply: tried")
      end
      clean.tried = sp.tried
    end
    if next(clean) == nil then return fail("invalid", "supply: empty") end
    d.supply = clean
  end

  if d.phase == "visit" then
    local site = route.sites[d.nextVisit]
    if not site or site.cell ~= d.cell then return fail("invalid", "phase: visit away from its cell") end
  end
  if not cursorOk(ctx, d) then return fail("invalid", "cursor: does not agree with the pose and leg") end
  -- Only a known turtle resting at the dock cell can have a verified dock (the safe direction).
  if d.dockVerified and not (d.known and not d.pending and d.cell == 1
    and d.pose.x == 0 and d.pose.y == 0 and d.pose.z == 0) then
    d.dockVerified = false
  end
  return d
end

-- A leg whose pose already reached its end: the step is done, the cursor follows.
local function settleCursor(d)
  if d.known and d.leg and not d.pending and samePose(d.pose, d.leg.step.to) then
    d.cell, d.leg, d.dockVerified = d.leg.step.cell, nil, false
    return true
  end
  return false
end

-- ---------------------------------------------------------------------------------------------
-- Pose subclass

local CropPose = setmetatable({}, { __index = pose.Pose })
CropPose.__index = CropPose

-- Writes the whole snapshot; the first failure latches the journal.
function CropPose:save()
  local owner = self.owner
  if owner.latched then return false, "latched" end
  local ok, err = state.save(self.path, self.data)
  if not ok then owner.latched = "save failed: " .. tostring(err) end
  return ok, err
end

-- A fuel difference decides a move only where the pack proved one fuel per move; the fuel stays
-- untouched while a move is pending, because nothing else runs until it is settled.
function CropPose:canUseMoveFuel(pending)
  return self.deps.movementFuel == true and type(pending.fuelBefore) == "number"
end

-- At the dock cell the marker is in front exactly when facing MARKER_FACING: that settles a
-- pending turn only when it separates the two recorded facings.
function CropPose:turnEvidence(pending)
  -- A block id alone cannot tell the marker from a twin beside it: only a dock whose marker is
  -- established as unique (deps.markerUnique) may settle by it; otherwise both candidates stay.
  if self.deps.markerUnique ~= true then return nil end
  local from = pending.from
  if from.x ~= 0 or from.y ~= 0 or from.z ~= 0 then return nil end
  local to = pose.nextPose(from, pending.op)
  local found, detail = self.deps.turtle.inspect()
  if found ~= true or type(detail) ~= "table" or detail.name ~= self.owner.cfg.dock.markerId then return nil end
  if to.f == M.MARKER_FACING and from.f ~= M.MARKER_FACING then return self:settle(to, "turned", "marker") end
  if from.f == M.MARKER_FACING and to.f ~= M.MARKER_FACING then return self:settle(from, "not_turned", "marker") end
  return nil
end

-- A new pending entry starts a new queue that nobody has drained.
function CropPose:journal(op)
  self.owner.drained = false
  return pose.Pose.journal(self, op)
end

-- Not decided: keep the pending entry so the candidates survive until the operator confirms.
function CropPose:undecided(kind, pending)
  return "unknown", { source = "ambiguous", kind = kind,
    candidates = { copy(pending.from), pose.nextPose(pending.from, pending.op) } }
end

-- ---------------------------------------------------------------------------------------------
-- Journal

local Journal = {}
Journal.__index = Journal

local function result(kind, code, detail) return { kind = kind, code = code, detail = detail } end

local function context(cfg, profile, route, deps)
  if type(cfg) ~= "table" or type(profile) ~= "table" or type(route) ~= "table" then
    return nil, "invalid: journal needs a config, profile and route"
  end
  if type(deps) ~= "table" or type(deps.turtle) ~= "table" then return nil, "invalid: journal needs deps.turtle" end
  local compiled = routeMod.compile(cfg, profile)
  if not compiled or compiled.fingerprint ~= route.fingerprint then
    return nil, "locked: the route does not match the config"
  end
  return { cfg = cfg, route = compiled, locked = lockedFor(cfg, compiled), profile = profile }
end

local function build(path, ctx, deps, data)
  local journal = setmetatable({ path = path, ctx = ctx, cfg = ctx.cfg, route = ctx.route }, Journal)
  local p, why = pose.new(path, deps, data, CropPose)
  if not p then return nil, "invalid: " .. tostring(why) end
  p.owner = journal
  journal.pose, journal.data = p, data
  return journal
end

-- file: the candidate that exists (the temp when the main is gone); path: the journal path.
local function recoveryText(file, path)
  return "Keep a copy of " .. file .. ", or delete " .. path .. " and " .. path .. ".tmp and run crop_farm setup with the turtle at the dock"
end

-- The settled snapshot the disk holds for ctx, or nil, "<code>: <instructions>" with the code missing,
-- damaged, future, locked or invalid; the files are never touched.
local function loadSnapshot(path, ctx)
  local data, reason = state.readCandidate(path)
  local file = path
  if not data then
    if reason ~= "missing" then
      return nil, "damaged: " .. path .. " cannot be read and was kept. " .. recoveryText(path, path)
    end
    local temp, tempReason = state.readCandidate(path .. ".tmp")
    if tempReason == "missing" then
      return nil, "missing: " .. path .. " is gone but the farm is configured. Put the turtle at the dock facing the first station and run crop_farm setup; work left in the field is not tracked after that"
    end
    if not temp then
      return nil, "damaged: " .. path .. ".tmp cannot be read and was kept. " .. recoveryText(path .. ".tmp", path)
    end
    data, file = temp, path .. ".tmp"
  end
  local clean, code, detail = validate(data, ctx)
  if not clean then
    if code == "future" then
      return nil, "future: " .. file .. " was written by a newer crop_farm and was kept. Run crop_farm update"
    elseif code == "locked" then
      return nil, "locked: " .. file .. " belongs to " .. detail .. " and was kept. Restore the old config, or clear the work at a finished pass: " .. recoveryText(file, path)
    end
    local settings = ""
    if type(detail) == "string" and (detail:find("^action:") or detail:find("^resume:") or detail:find("^budget:")) then
      -- A saved action depends on config settings (collector, fuel items, seed or core options): editing them can
      -- invalidate it, and that is fixed by putting them back, never by deleting the state.
      settings = "If collector, fuelItems, seedKeep or a core option was edited since the work was saved, restore the old config first. Otherwise: "
    end
    return nil, "invalid: " .. file .. " failed its checks (" .. detail .. ") and was kept. " .. settings .. recoveryText(file, path)
  end
  -- The snapshot as the journal will hold it must itself pass: a finished leg may carry the
  -- cursor somewhere the phase does not allow, and that is held with the files kept.
  settleCursor(clean)
  local settled, _, why2 = validate(clean, ctx)
  if not settled then
    return nil, "invalid: " .. file .. " does not hold together after its last step (" .. tostring(why2) .. ") and was kept. " .. recoveryText(file, path)
  end
  return settled
end

-- Loads the journal for an existing farm. nil, "<code>: <instructions>" with the code missing,
-- damaged, future, locked or invalid; the files are never touched.
function M.open(path, cfg, profile, route, deps)
  path = path or M.PATH
  local ctx, why = context(cfg, profile, route, deps)
  if not ctx then return nil, why end
  local settled, message = loadSnapshot(path, ctx)
  if not settled then return nil, message end
  return build(path, ctx, deps, settled)
end

-- Reads the disk again into this journal (the same object, so nav and the other holders keep working)
-- and lifts a save-failure latch. true, or nil, "<code>: <instructions>" with the latch and the memory
-- untouched. The disk is the truth after a failed save: the in-memory snapshot is never trusted again.
function Journal:reopen()
  local settled, message = loadSnapshot(self.path, self.ctx)
  if not settled then return nil, message end
  replace(self.data, settled)
  self.pose.unsaved = nil
  self.latched = nil
  self.drained = false
  return true
end

-- First setup: writes a fresh snapshot. Refuses when any saved state exists.
function M.create(path, cfg, profile, route, deps)
  path = path or M.PATH
  local ctx, why = context(cfg, profile, route, deps)
  if not ctx then return nil, why end
  if fs.exists(path) or fs.exists(path .. ".tmp") then
    return nil, "exists: " .. path .. " is already there and was kept. " .. recoveryText(path, path)
  end
  local clean, _, detail = validate(M.initial(cfg, ctx.route), ctx)
  if not clean then return nil, "invalid: " .. tostring(detail) end
  local journal, err = build(path, ctx, deps, clean)
  if not journal then return nil, err end
  local saved, saveErr = journal.pose:save()
  if not saved then return nil, "save_failed: " .. tostring(saveErr) end
  return journal
end

-- A copy of the snapshot.
function Journal:read()
  return copy(self.data)
end

-- Applies changes (key -> value; false clears an optional field or pose entry) as one validated
-- save. On a failed save the old snapshot returns in memory and the journal latches.
function Journal:change(changes)
  if self.latched then return false, "latched" end
  local candidate = copy(self.data)
  for k, v in pairs(changes) do
    if v == false and not BOOLEAN[k] then candidate[k] = nil else candidate[k] = copy(v) end
  end
  local clean, code, why = validate(candidate, self.ctx)
  if not clean then return false, code .. ": " .. tostring(why) end
  if candidate.dockVerified and not clean.dockVerified then return false, "invalid: dockVerified: not at the dock" end
  local backup = copy(self.data)
  replace(self.data, clean)
  if not self.pose:save() then
    replace(self.data, backup)
    return false, "save_failed"
  end
  return true
end

-- Saves a patch of the cursor, leg, action and timer fields. false clears an optional field.
function Journal:commit(patch)
  if type(patch) ~= "table" then return false, "invalid: patch must be a table" end
  for k in pairs(patch) do
    if type(k) ~= "string" or not PATCHABLE[k] then return false, "invalid: field cannot be patched" end
  end
  return self:change(patch)
end

-- Waits for queued turtle work; evidence read before this can describe the wrong moment.
function Journal:drain()
  self.pose:drain()
  self.drained = true -- only once the barrier has returned
end

-- Would this change leave a snapshot that validates? Nothing is saved or changed.
function Journal:accepts(changes)
  local candidate = copy(self.data)
  for k, v in pairs(changes) do
    if v == false and not BOOLEAN[k] then candidate[k] = nil else candidate[k] = copy(v) end
  end
  local clean, code, why = validate(candidate, self.ctx)
  if not clean then return false, code .. ": " .. tostring(why) end
  return true
end

function Journal:candidates()
  local d = self.data
  if d.pending then return { copy(d.pending.from), pose.nextPose(d.pending.from, d.pending.op) } end
  if d.leg and not d.known then return { copy(d.leg.step.from), copy(d.leg.step.to) } end
  return {}
end

-- After a pose verdict: the cursor follows a finished step, and the dock check is void.
function Journal:reconcile(verdict)
  local d = self.data
  local changes = {}
  if verdict ~= "ok" and d.dockVerified then changes.dockVerified = false end
  if d.known and d.leg and not d.pending and samePose(d.pose, d.leg.step.to) then
    changes.cell, changes.leg, changes.dockVerified = d.leg.step.cell, false, false
  end
  if next(changes) == nil then return true end
  return self:change(changes)
end

-- Decides an interrupted move or turn. Ok kinds: ok, moved, not_moved, turned, not_turned (code).
-- An error with candidates when the pose cannot be decided: use confirmPose.
function Journal:recoverPose()
  if self.latched then return result("error", "save_failed") end
  local verdict, detail = self.pose:recover() -- drains first; an error here leaves the flag down
  self.drained = true
  if detail and detail.saveFailed then return result("error", "save_failed") end
  if verdict == "unknown" then
    return result("error", "pose_unknown", { candidates = self:candidates() })
  end
  if not self:reconcile(verdict) then return result("error", self.latched and "save_failed" or "bad_state") end
  return result("ok", verdict, { source = detail and detail.source })
end

-- The operator's reading of the turtle's pose from F3 (world coordinates, as in the dock).
-- reanchor = false: it must be one of the candidates of the interrupted step. reanchor = true:
-- the turtle stands at the dock; the pose becomes home, the visit and repair are kept as a
-- resume, and the dock must be verified again before work.
function Journal:confirmPose(actual, reanchor)
  if self.latched then return result("error", "save_failed") end
  if type(reanchor) ~= "boolean" then return result("error", "bad_request") end
  -- A reading taken before queued turtle work settled can be a step behind: finish the barrier
  -- and ask again.
  if not self.drained and (self.data.pending or not self.data.known) then
    self:drain()
    return result("error", "stale_reading")
  end
  local here, why = M.routePose(self.cfg.dock, actual)
  if not here then return result("error", "bad_pose", { why = why }) end
  local d = self.data
  local changes
  if reanchor then
    if not samePose(here, HOME) then return result("error", "not_at_dock") end
    changes = { known = true, pose = copy(HOME), pending = false, leg = false, cell = 1,
      phase = "home", dockVerified = false }
    -- A column visit saved as "leave" (the cell was read clean, the pose is known from this journal)
    -- loses that proof with the re-anchor: the pose now comes from the operator, so the cell is read again.
    local sub = d.substep
    if sub == "leave" then
      sub = "raise"
      changes.substep = sub
    end
    -- An unsettled optional core call (kind weak) stays in the action field across the re-anchor: the
    -- queued work may still land, so only cores.recover (after the deployment's settle) clears it, and the
    -- journal accepts no leg while it stands. The crop intent it was holding in the resume stays there.
    if d.action ~= nil and M.CROP_KINDS[d.action.kind] then
      -- The crop repair leaves the single action field for the resume, which replays to its visit.
      changes.action = false
      changes.resume = { visit = d.action.visit, substep = sub, action = copy(d.action) }
    elseif d.resume == nil and d.phase ~= "home" and d.nextVisit <= #self.route.sites then
      changes.resume = { visit = d.nextVisit, substep = sub }
    end
  else
    local pick
    for _, candidate in ipairs(self:candidates()) do
      if samePose(candidate, here) then pick = candidate end
    end
    if not pick then return result("error", "pose_mismatch", { candidates = self:candidates() }) end
    changes = { known = true, pose = copy(pick), pending = false, dockVerified = false }
    if d.leg and samePose(pick, d.leg.step.to) then
      changes.cell, changes.leg = d.leg.step.cell, false
    end
  end
  local ok = self:change(changes)
  if not ok then return result("error", self.latched and "save_failed" or "bad_state") end
  return result("ok", "confirmed", { pose = copy(self.data.pose) })
end

-- ---------------------------------------------------------------------------------------------
-- Reconfigure

local function lockedShape(l)
  if type(l) ~= "table" or not exact(l, set("crop", "geometry", "fingerprint")) then return nil end
  local g = l.geometry
  if type(l.crop) ~= "string" or l.crop == "" or type(l.fingerprint) ~= "string" or l.fingerprint == "" then return nil end
  if type(g) ~= "table" or not exact(g, set("length", "rows", "dock")) then return nil end
  if not profiles.safeInt(g.length) or g.length < 1 or not profiles.safeInt(g.rows) or g.rows < 1 then return nil end
  local dock = g.dock
  if type(dock) ~= "table" or not exact(dock, set("x", "y", "z", "f", "markerId")) then return nil end
  if not pose.validPose(dock) or not profiles.safeInt(dock.x) or not profiles.safeInt(dock.y)
    or not profiles.safeInt(dock.z) or not profiles.validId(dock.markerId) then return nil end
  return { crop = l.crop, length = g.length, rows = g.rows, fingerprint = l.fingerprint,
    dock = { x = dock.x, y = dock.y, z = dock.z, f = dock.f, markerId = dock.markerId } }
end

-- What the saved snapshot locked the farm to: { crop, length, rows, dock, fingerprint }, read without a
-- config (reconfigure and an interrupted setup need it before any config can be trusted). The files are
-- never touched. nil, "<code>: <instructions>" with the code missing, damaged, future or invalid.
function M.readLocked(path)
  path = path or M.PATH
  local data, reason = state.readCandidate(path)
  local file = path
  if not data then
    if reason ~= "missing" then
      return nil, "damaged: " .. path .. " cannot be read and was kept. " .. recoveryText(path, path)
    end
    local temp, tempReason = state.readCandidate(path .. ".tmp")
    if tempReason == "missing" then return nil, "missing: " .. path .. " does not exist" end
    if not temp then
      return nil, "damaged: " .. path .. ".tmp cannot be read and was kept. " .. recoveryText(path .. ".tmp", path)
    end
    data, file = temp, path .. ".tmp"
  end
  if type(data) ~= "table" then return nil, "invalid: " .. file .. " is not a saved farm and was kept" end
  if isInt(data.v) and data.v > M.VERSION then
    return nil, "future: " .. file .. " was written by a newer crop_farm and was kept. Run crop_farm update"
  end
  local locked = data.v == M.VERSION and lockedShape(data.locked) or nil
  if not locked then
    return nil, "invalid: " .. file .. " does not name its crop and dock and was kept. " .. recoveryText(file, path)
  end
  return locked
end

-- The farm is set up again for cfg (another crop or size) at the same dock: the snapshot is replaced by a
-- fresh one locked to the new route, in one save. Only a settled turtle at a verified dock qualifies, with
-- no saved world action or repair, no step under way and the dock and marker exactly as locked. false, why
-- leaves everything as it was (memory and disk); a failed save latches the journal like any other.
function Journal:reconfigure(cfg, profile, route)
  if self.latched then return false, "latched" end
  local d = self.data
  if not d.known or d.pending then return false, "pose: not settled" end
  if d.dockVerified ~= true then return false, "dock: not verified" end
  if not (d.cell == 1 and samePose(d.pose, HOME)) then return false, "pose: not at the dock" end
  if d.action ~= nil or d.resume ~= nil or d.leg ~= nil or d.budget ~= nil then
    return false, "repair: a saved action or repair is still open"
  end
  local ctx, why = context(cfg, profile, route, self.pose.deps)
  if not ctx then return false, why end
  if not deepEqual(ctx.locked.geometry.dock, self.ctx.locked.geometry.dock) then
    return false, "locked: the dock and marker are fixed"
  end
  local fresh = M.initial(cfg, ctx.route)
  fresh.dockVerified = true
  local clean, _, detail = validate(fresh, ctx)
  if not clean then return false, "invalid: " .. tostring(detail) end
  local backup, old = copy(d), { ctx = self.ctx, cfg = self.cfg, route = self.route }
  replace(d, clean)
  self.ctx, self.cfg, self.route = ctx, cfg, ctx.route
  if not self.pose:save() then
    replace(d, backup)
    self.ctx, self.cfg, self.route = old.ctx, old.cfg, old.route
    return false, "save_failed"
  end
  return true
end

return M
