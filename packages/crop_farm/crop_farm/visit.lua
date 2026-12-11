-- crop_farm.visit: one visit to one site of the compiled route, as bounded steps. The turtle stands at
-- cruise above the crop cell (a column visit lowers one cell to reach the second segment). Every
-- cut follows one order: check room (and one planting item for an age crop), save the intent as
-- Snapshot.action, select a slot outside the fuel slot, look at the cell once more as the LAST call,
-- dig, and read the cell again to confirm. The look before the dig (and before a placement) is the
-- freshest the turtle can have: a call that yields can still let the cell change, so nothing runs
-- between that look and the dig, and the result is checked afterwards.
-- An age crop's empty cell becomes a saved plant_pending repair before its first placement; a plot
-- that cannot be replanted keeps the turtle at the visit with the repair saved.
-- Results: { kind, code?, detail? } as in the plan.
--   continue  one more bounded step is due (progress was saved)
--   done      the visit is consumed: the cursor moved on in the same save that cleared the action
--             (code site_blocked: an untouched foreign block or unsupported state was seen)
--   wait      hold here with the repair saved: plant_failed, dig_failed, site_blocked
--   supply    a dock trip may help: out_of_seed, inventory_full (nothing was cut)
--   blocked   a vertical step was refused (nav): the same step is retried
--   error     operator recovery: save_failed, bad_state, pose_unknown, pending_recovery, action_busy,
--             repair_pending, profile_unqualified
-- A cut counts (detail.cut) only when this call confirmed it; a cut found done after a restart is
-- never counted, because the yield of an interrupted call is ambiguous.
local util = require("turtle_lib.util")
local profiles = require("crop_farm.profiles")
local routeMod = require("crop_farm.route")
local journal = require("crop_farm.journal")
local config = require("crop_farm.config")
local inventory = require("turtle_lib.inventory")
local depot = require("crop_farm.depot")

local isInt, copy = util.isInt, util.copy
local result, failOf, slimScan = depot.shared.result, depot.shared.failOf, depot.shared.slimScan
local CRUISE_Y, LOWER_Y = routeMod.CRUISE_Y, routeMod.LOWER_Y
local FUEL_SLOT = config.FUEL_SLOT

local M = {}

local KINDS = { ok = true, continue = true, done = true, wait = true, supply = true, error = true, blocked = true }
local FAMILIES = { age = true, column = true, fruit = true }

-- ---------------------------------------------------------------------------------------------
-- Entry checks

local function badState(why) return result("error", "bad_state", { why = why }) end

local function unqualified(what) return result("error", "profile_unqualified", { what = what }) end

-- The evidence that lets a profile touch the world: the record, the tool, the worst-case drops, the
-- stack limit of a planting item and, for columns, the qualified clear-column geometry.
local function qualify(ctx)
  local p = ctx.profile
  if not FAMILIES[p.family] or type(p.blockId) ~= "string" then return unqualified("profile") end
  if type(p.evidence) ~= "table" then return unqualified("evidence") end
  if p.tool ~= "bare" and not profiles.validId(p.tool) then return unqualified("tool") end
  if not profiles.isList(p.drops) or #p.drops == 0 then return unqualified("drops") end
  if p.family == "age" and not (profiles.safeInt(p.matureAge) and p.matureAge >= 1 and p.seedId ~= nil
    and profiles.safeInt(p.seedStack) and p.seedStack >= 1) then
    return unqualified("seed")
  end
  if p.family == "column" then
    local q = ctx.deps.cropQualification
    if type(q) ~= "table" or q.columnClearance ~= true then return unqualified("column") end
  end
  return nil
end

local function checkCtx(ctx)
  if type(ctx) == "table" and type(ctx.deps) == "table" and type(ctx.deps.turtle) == "table"
    and type(ctx.config) == "table" and type(ctx.profile) == "table" and type(ctx.route) == "table"
    and type(ctx.journal) == "table" and type(ctx.journal.data) == "table" and type(ctx.journal.route) == "table"
    and type(ctx.nav) == "table" and type(ctx.nav.isAir) == "function" and type(ctx.nav.step) == "function" then
    local t = ctx.deps.turtle
    for _, name in ipairs({ "inspectDown", "digDown", "placeDown", "select", "getItemDetail", "getItemCount" }) do
      if type(t[name]) ~= "function" then return badState("ctx") end
    end
    return nil
  end
  return badState("ctx")
end

local function sameTarget(a, b)
  return type(a) == "table" and a.x == b.x and a.y == b.y and a.z == b.z
end

-- The environment of one call, or nil, result. Every visit is validated against the compiled cursor and
-- the settled pose before anything is read from the field.
local function open(ctx, site)
  local bad = checkCtx(ctx)
  if bad then return nil, bad end
  bad = qualify(ctx)
  if bad then return nil, bad end
  -- The profile and config must be the ones the journal locked its route to.
  local compiled = routeMod.compile(ctx.config, ctx.profile)
  if not compiled or compiled.fingerprint ~= ctx.journal.route.fingerprint then return nil, badState("profile") end
  local j = ctx.journal
  if j.latched then return nil, result("error", "save_failed") end
  local d = j.data
  if not d.known then return nil, result("error", "pose_unknown") end
  if d.pending then return nil, result("error", "pending_recovery") end
  if type(site) ~= "table" or not isInt(site.index) then return nil, badState("site") end
  local cs = j.route.sites[site.index]
  if not cs or site.cell ~= cs.cell or not sameTarget(site.target, cs.target) then return nil, badState("site") end
  if d.phase ~= "visit" or d.nextVisit ~= cs.index or d.cell ~= cs.cell then return nil, badState("cursor") end
  local c = j.route.cells[cs.cell]
  local p = d.pose
  local lowered = ctx.profile.family == "column" and p.y == LOWER_Y
  if not c or p.x ~= c.x or p.z ~= c.z or not (p.y == CRUISE_Y or lowered) then return nil, badState("pose") end
  return { ctx = ctx, j = j, d = d, t = ctx.deps.turtle, profile = ctx.profile, site = cs, nav = ctx.nav }
end

local function where(env, extra)
  local out = { site = env.site.index, row = env.site.row, column = env.site.column }
  for k, v in pairs(extra or {}) do out[k] = v end
  return out
end

-- ---------------------------------------------------------------------------------------------
-- Reading the crop cell

-- air | unclear | foreign (a block that is not this crop) | invalid (this crop, an age that is not
-- a whole number from 0 to the mature age) | immature | mature | target (fruit or column segment).
local function classify(env, found, detail)
  local p = env.profile
  if found == false then
    if env.nav.isAir(found, detail) then return { kind = "air" } end
    return { kind = "unclear" }
  end
  if found ~= true or type(detail) ~= "table" or type(detail.name) ~= "string" then return { kind = "unclear" } end
  if detail.name ~= p.blockId then return { kind = "foreign", id = detail.name } end
  if p.family ~= "age" then return { kind = "target", id = detail.name } end
  local age = type(detail.state) == "table" and detail.state.age
  if not isInt(age) or age < 0 or age > p.matureAge then return { kind = "invalid", id = detail.name } end
  return { kind = age == p.matureAge and "mature" or "immature", id = detail.name, age = age, info = copy(detail) }
end

-- The one classifier of an inspect reply (also used by crop_farm.cores to judge a recovery read).
M.classify = classify
M.qualify = qualify

local function look(env)
  local found, detail = env.t.inspectDown()
  return classify(env, found, detail)
end

-- Is this reading one a cut may follow? The exact registered mature age, or the fruit or segment itself.
local function permits(env, cls)
  return cls.kind == (env.profile.family == "age" and "mature" or "target")
end

-- The pose must be where the layer is cut from: cruise for the crop cell and the third segment, one
-- cell lower for the second.
local function poseFits(env, layer)
  return env.d.pose.y == (layer == "second" and LOWER_Y or CRUISE_Y)
end

-- ---------------------------------------------------------------------------------------------
-- Saving progress

local function commit(env, patch)
  local ok, why = env.j:commit(patch)
  if not ok then return failOf(why) end
  return nil
end

-- The visit is over: the action clears and the cursor moves on in one save (the last site hands the
-- pass to the return).
local function complete(env, code, detail)
  local idx = env.site.index
  local patch = { action = false, nextVisit = idx + 1, substep = "check", budget = false,
    phase = idx >= #env.j.route.sites and "returning" or "outbound" }
  if env.d.resume and env.d.resume.visit == idx then patch.resume = false end
  local bad = commit(env, patch)
  if bad then return bad end
  return result("done", code, detail or where(env))
end

-- The planting-item sighting of a pass survives a supply pause: saved before returning supply.
local function markMature(env)
  if env.d.passSawMature then return nil end
  return commit(env, { passSawMature = true })
end

local function hold(env, code, extra)
  return result("wait", code, where(env, extra))
end

local function reason(why)
  return type(why) == "string" and string.sub(why, 1, 80) or nil
end

-- An optional extra: its answer must be a Result a hook may give: ok or continue (go on), or wait,
-- supply, error, blocked (hold, returned as it is). done is the visit's own word for a moved cursor, so
-- a hook never gives it. A throw or a malformed answer is an error, never a crash of the visit.
local function extra(fn, ...)
  local ok, r = pcall(fn, ...)
  if not ok then
    if r == "Terminated" then error(r, 0) end
    return badState("extra")
  end
  if type(r) ~= "table" or not KINDS[r.kind] or r.kind == "done" then return badState("extra") end
  return r
end

-- ---------------------------------------------------------------------------------------------
-- Cutting

local function vertical(env, op)
  local d = env.d
  local v = routeMod.vertical(env.j.route, env.site.cell, op, d.pose.f)
  if not v then return nil, badState("vertical") end
  return v
end

-- The guarded descent from cruise (nav looks at the cell below right before it moves): nil when it
-- went down, else the result that stops.
local function descend(env)
  local v, bad = vertical(env, "down")
  if not v then return bad end
  local r = env.nav:step(v, true)
  if r.kind ~= "ok" then return r end
  return nil
end

-- Where native drops would go if compatible stacks were taken first over the whole round, then empty
-- slots, wrapping through slot 16. True when any drop could reach slot 16, or does not fit at all. This
-- is the conservative alternative to the observed order (reachesFuelInOrder): both must stay clear.
local function reachesFuelCompatFirst(env, scan, rows, start)
  local t = env.t
  local name, space, empty = {}, {}, {}
  for i = 1, 16 do
    local it = scan.slots[i]
    if it then
      name[i] = it.name
      if it.nbt == nil and isInt(it.space) then space[i] = it.space end
    else
      empty[i] = t.getItemCount(i) == 0
    end
  end
  for _, row in ipairs(rows) do
    local left = row.count
    for k = 0, 15 do
      local i = (start - 1 + k) % 16 + 1
      if left > 0 and name[i] == row.id and (space[i] or 0) > 0 then
        local take = math.min(space[i], left)
        space[i], left = space[i] - take, left - take
        if i == FUEL_SLOT then return true end
      end
    end
    for k = 0, 15 do
      local i = (start - 1 + k) % 16 + 1
      if left > 0 and empty[i] then
        local take = math.min(row.limit, left)
        empty[i], name[i], space[i], left = false, row.id, row.limit - take, left - take
        if i == FUEL_SLOT then return true end
      end
    end
    if left > 0 then return true end
  end
  return false
end

-- The observed insertion order (round 3 iso logs): from the selected slot forward, wrapping, each slot
-- in turn takes the drop when it is empty or holds the same item with room. An empty selected slot is
-- taken even when a compatible stack sits elsewhere. True when any drop could reach slot 16, or does not
-- fit at all.
local function reachesFuelInOrder(env, scan, rows, start)
  local t = env.t
  local name, space, empty = {}, {}, {}
  for i = 1, 16 do
    local it = scan.slots[i]
    if it then
      name[i] = it.name
      if it.nbt == nil and isInt(it.space) then space[i] = it.space end
    else
      empty[i] = t.getItemCount(i) == 0
    end
  end
  for _, row in ipairs(rows) do
    local left = row.count
    for k = 0, 15 do
      local i = (start - 1 + k) % 16 + 1
      if left > 0 then
        if name[i] == row.id and (space[i] or 0) > 0 then
          local take = math.min(space[i], left)
          space[i], left = space[i] - take, left - take
          if i == FUEL_SLOT then return true end
        elseif empty[i] then
          local take = math.min(row.limit, left)
          empty[i], name[i], space[i], left = false, row.id, row.limit - take, left - take
          if i == FUEL_SLOT then return true end
        end
      end
    end
    if left > 0 then return true end
  end
  return false
end

local function reachesFuel(env, scan, rows, start)
  return reachesFuelInOrder(env, scan, rows, start) or reachesFuelCompatFirst(env, scan, rows, start)
end

-- The slot to select so that no native drop of a worst-case cut can reach the fuel slot. nil when no
-- slot qualifies.
local function dropSlot(env, prefer)
  local ok, scan = pcall(inventory.scan, env.t)
  if not ok then
    if scan == "Terminated" then error(scan, 0) end
    return nil
  end
  if type(scan) ~= "table" or scan.size ~= 16 or type(scan.slots) ~= "table" then return nil end
  local rows, order = {}, {}
  for _, drop in ipairs(env.profile.drops) do
    local row = rows[drop.id]
    if row then
      row.count, row.limit = row.count + drop.count, math.min(row.limit, drop.stackLimit)
    else
      row = { id = drop.id, count = drop.count, limit = drop.stackLimit }
      rows[drop.id] = row
      order[#order + 1] = row
    end
  end
  local candidates = { prefer }
  for i = 1, FUEL_SLOT - 1 do candidates[#candidates + 1] = i end
  for _, c in ipairs(candidates) do
    if not reachesFuel(env, scan, order, c) then return c end
  end
  return nil
end

-- Room for the whole worst cut, and for an age crop one held planting item. nil, slot on go;
-- else the result that stops (supply, or an error). The slot is one whose drops cannot reach slot 16.
local function admit(env)
  local r = depot.headroom(env.ctx)
  if r.kind ~= "ok" then return r end
  local prefer = 1
  if env.profile.family == "age" then
    prefer = depot.seedSlot(env.ctx, nil)
    if not prefer then return result("supply", "out_of_seed", where(env)) end
  end
  local slot = dropSlot(env, prefer)
  if not slot then return result("supply", "inventory_full", where(env, { cause = "routing" })) end
  return nil, slot
end

-- The fruit is cut and saved as spent: the extra answers, then completion is saved here (the cursor
-- moves only in that save).
local function finishFruit(env, extras, layer, cut)
  if extras and extras.afterCut then
    local x = extra(extras.afterCut, env.ctx, env.site, layer)
    if x.kind ~= "ok" and x.kind ~= "continue" then return x end
  end
  return complete(env, nil, where(env, { layer = layer, cut = cut }))
end

-- The layer is spent (cut, or found cut): the next substep and its saved state. A fruit visit is
-- consumed at once when nobody confirmed the cut, else it waits in substep finish for the extra.
local function spend(env, a, confirmed)
  local layer = a.layer
  if env.profile.family == "age" then
    local plant = { kind = "plant_pending", visit = a.visit, id = a.id, seedBefore = a.seedBefore }
    local bad = commit(env, { action = plant, substep = "finish" })
    if bad then return bad end
  elseif layer == "third" or layer == "second" then
    local bad = commit(env, { action = false, substep = layer == "third" and "lower" or "raise" })
    if bad then return bad end
  else
    if not confirmed then return complete(env, nil, where(env, { layer = layer })) end
    local bad = commit(env, { action = false, substep = "finish" })
    if bad then return bad end
  end
  return result("continue", nil, where(env, { layer = layer }))
end

local function advance(env, a) return spend(env, a, false) end

-- A dig the turtle reported done: spent and saved first, then the cell is read; the extra runs only when
-- the cell is as a cut leaves it. Anything foreign there holds the visit with the spent state saved.
local function afterDig(env, extras, a)
  local r = spend(env, a, true)
  if r.kind ~= "continue" then return r end
  r.detail.cut = true
  local after = look(env)
  if after.kind ~= "air" and not permits(env, after) and after.kind ~= "immature" then
    return hold(env, "site_blocked", { cause = after.kind, found = after.id, layer = a.layer })
  end
  if after.kind ~= "air" then return r end
  if env.profile.family == "fruit" then return finishFruit(env, extras, a.layer, true) end
  if extras and extras.afterCut then
    local x = extra(extras.afterCut, env.ctx, env.site, a.layer)
    if x.kind ~= "ok" and x.kind ~= "continue" then return x end
  end
  return r
end

-- A saved harvest whose cell no longer permits a cut.
local function resolve(env, extras, a, cls)
  if cls.kind == "air" then return advance(env, a) end
  -- A crop of this kind stands there, younger than the mature age: the plot is planted already.
  if cls.kind == "immature" then return complete(env, nil, where(env, { immature = true })) end
  return hold(env, "site_blocked", { cause = cls.kind, found = cls.id, layer = a.layer })
end

-- Guard and dig for a saved harvest. The look immediately before the dig is the last call.
local function cutNow(env, extras, a, slot)
  if not poseFits(env, a.layer) then return badState("pose") end
  local t = env.t
  if t.select(slot) ~= true then return hold(env, "dig_failed", { layer = a.layer, cause = "select" }) end
  local cls = look(env)
  if not permits(env, cls) then return resolve(env, extras, a, cls) end
  local dug, why = t.digDown()
  -- A dig the turtle reports done spends the layer: saved before anything is read again, so growth
  -- after it can never bring this layer back for a second cut.
  if dug == true then return afterDig(env, extras, a) end
  local after = look(env)
  if after.kind == "air" then return advance(env, a) end
  if permits(env, after) then
    return hold(env, "dig_failed", { layer = a.layer, reason = reason(why) })
  end
  return resolve(env, extras, a, after)
end

-- An outstanding harvest: read the cell, retry only while a fresh guard permits it.
local function settleHarvest(env, extras, a)
  if not poseFits(env, a.layer) then return badState("pose") end
  local cls = look(env)
  if not permits(env, cls) then return resolve(env, extras, a, cls) end
  local stop, slot = admit(env)
  if stop then return stop end
  if env.profile.family == "age" then
    -- The crop still stands, so nothing was cut: the baseline for finding the harvest stock is taken now.
    local fresh = copy(a)
    fresh.seedBefore = slimScan(env.ctx)
    local bad = commit(env, { action = fresh })
    if bad then return bad end
    a = fresh
  end
  return cutNow(env, extras, a, slot)
end

-- A cut the survey just allowed: sighting saved, room checked, intent saved, then the cut.
local function startCut(env, extras, layer)
  if not poseFits(env, layer) then return badState("pose") end
  local bad = markMature(env)
  if bad then return bad end
  local stop, slot = admit(env)
  if stop then return stop end
  local p = env.profile
  local a = { kind = "harvest", visit = env.site.index, layer = layer, id = p.blockId }
  if p.family == "age" then
    a.age = p.matureAge
    a.seedBefore = slimScan(env.ctx)
  end
  bad = commit(env, { action = a, substep = layer == "second" and "bottom" or "top" })
  if bad then return bad end
  return cutNow(env, extras, a, slot)
end

-- ---------------------------------------------------------------------------------------------
-- Planting

-- A saved plant_pending: any matching crop satisfies it; an empty cell is planted with a live item;
-- anything else holds the repair.
local function settlePlant(env, a)
  local p = env.profile
  local cls = look(env)
  if cls.id == p.blockId then return complete(env) end
  if cls.kind ~= "air" then return hold(env, "site_blocked", { cause = cls.kind, found = cls.id }) end
  local slot = depot.seedSlot(env.ctx, a.seedBefore)
  if not slot then return result("supply", "out_of_seed", where(env)) end
  local t = env.t
  -- The selection and the exact planting item are checked, then the cell is looked at last.
  local held = t.select(slot) == true and t.getItemDetail(slot) or nil
  if type(held) ~= "table" or held.name ~= p.seedId or held.nbt ~= nil or not isInt(held.count) or held.count < 1 then
    return hold(env, "plant_failed", { cause = "stale_item" })
  end
  local now = look(env) -- the last look before the placement
  if now.id == p.blockId then return complete(env) end
  if now.kind ~= "air" then return hold(env, "site_blocked", { cause = now.kind, found = now.id }) end
  local ok, why = t.placeDown()
  if not ok then return hold(env, "plant_failed", { cause = "refused", reason = reason(why) }) end
  local after = look(env)
  if after.id ~= p.blockId then return hold(env, "plant_failed", { cause = "unconfirmed" }) end
  return complete(env, nil, where(env, { planted = true }))
end

-- ---------------------------------------------------------------------------------------------
-- The visit by family

local function stepAge(env, extras)
  local p = env.profile
  local cls = look(env)
  if cls.kind == "mature" then return startCut(env, extras, "crop") end
  if cls.kind == "immature" then
    if extras and extras.beforeCut then
      local x = extra(extras.beforeCut, env.ctx, env.site, cls.info)
      if x.kind ~= "ok" then return x end
    end
    return complete(env, nil, where(env, { immature = true }))
  end
  if cls.kind == "air" then
    local a = { kind = "plant_pending", visit = env.site.index, id = p.blockId }
    local bad = commit(env, { action = a, substep = "finish" })
    if bad then return bad end
    return settlePlant(env, a)
  end
  return complete(env, "site_blocked", where(env, { cause = cls.kind, found = cls.id }))
end

local function stepFruit(env, extras)
  if env.d.substep == "finish" then
    -- Cut and saved as spent: the cell must still be as a cut leaves it before the extra answers.
    local cls = look(env)
    if cls.kind ~= "air" and cls.kind ~= "target" then
      return hold(env, "site_blocked", { cause = cls.kind, found = cls.id, layer = "fruit" })
    end
    return finishFruit(env, extras, "fruit", nil)
  end
  local cls = look(env)
  if cls.kind == "target" then return startCut(env, extras, "fruit") end
  if cls.kind == "air" then return complete(env, nil, where(env, { empty = true })) end
  return complete(env, "site_blocked", where(env, { cause = cls.kind, found = cls.id }))
end

-- The third segment from cruise, the descent, the second from one cell lower, the rise: the visit
-- never moves horizontally below cruise, and a layer that was cut or found absent is not looked at as a
-- permission to cut another.
-- Up from the second-cell station (a retreat, budgeted by nav) and the visit's end: the only places
-- the column visit completes after a descent.
local function rise(env)
  if env.d.pose.y ~= LOWER_Y then return nil end
  local v, bad = vertical(env, "up")
  if not v then return bad end
  local r = env.nav:step(v, false)
  if r.kind ~= "ok" then return r end
  return nil
end

-- The ascent after a clean reading, and the visit's end.
local function leave(env)
  local stop = rise(env)
  if stop then return stop end
  return complete(env)
end

local function stepColumn(env, extras)
  local d = env.d
  local sub = d.substep
  if sub == "top" then sub = "check" end -- no intent saved: look again
  if sub == "check" then
    if d.pose.y ~= CRUISE_Y then return badState("pose") end
    local cls = look(env)
    if cls.kind == "target" then return startCut(env, extras, "third") end
    if cls.kind == "air" then
      local bad = commit(env, { substep = "lower" })
      if bad then return bad end
      return result("continue", nil, where(env))
    end
    return complete(env, "site_blocked", where(env, { cause = cls.kind, found = cls.id }))
  end
  if sub == "lower" then
    if d.pose.y == CRUISE_Y then
      local stop = descend(env)
      if stop then return stop end
    end
    local bad = commit(env, { substep = "bottom" })
    if bad then return bad end
    return result("continue", nil, where(env))
  end
  if sub == "bottom" then
    if d.pose.y == CRUISE_Y then -- replayed to the station: the guarded descent first
      local stop = descend(env)
      if stop then return stop end
      return result("continue", nil, where(env, { replay = true }))
    end
    local cls = look(env)
    if cls.kind == "target" then return startCut(env, extras, "second") end
    if cls.kind == "air" then
      local bad = commit(env, { substep = "raise" })
      if bad then return bad end
      return result("continue", nil, where(env))
    end
    -- Something foreign in the second cell: the survey outcome and the ascent are saved together,
    -- before the turtle moves; the visit then ends in the finish substep.
    local bad = commit(env, { substep = "finish" })
    if bad then return bad end
    d = env.d
  end
  if sub == "leave" then return leave(env) end
  if sub == "finish" or d.substep == "finish" then
    local stop = rise(env)
    if stop then return stop end
    return complete(env, "site_blocked", where(env, { cause = "foreign" }))
  end
  -- raise: every entry reads the second cell live before the turtle may leave it. A saved raise is
  -- never a permission, so a replay from cruise (crash after the rise, re-anchor) descends and reads
  -- again.
  if d.pose.y == CRUISE_Y then
    local stop = descend(env)
    if stop then return stop end
    return result("continue", nil, where(env, { replay = true }))
  end
  if d.pose.y ~= LOWER_Y then return badState("pose") end
  local cls = look(env)
  -- Air, or the matching segment standing there (left standing): the way up is clear.
  if cls.kind ~= "air" and cls.kind ~= "target" then
    return hold(env, "site_blocked", { cause = cls.kind, found = cls.id, layer = "second" })
  end
  -- The clean reading is saved before the rise: from here the journal's own pose knowledge is proof
  -- enough, and a crash after the rise finishes without another trip.
  local bad = commit(env, { substep = "leave" })
  if bad then return bad end
  return leave(env)
end

-- ---------------------------------------------------------------------------------------------
-- Entry points

-- A crop repair kept in resume.action comes back to the action field once the turtle is at its visit.
local function adopt(env)
  local d = env.d
  local r = d.resume
  if not (r and r.action) then return nil end
  if r.visit ~= env.site.index then return result("error", "repair_pending", { visit = r.visit }) end
  if d.action ~= nil then return nil end
  return commit(env, { action = copy(r.action), substep = r.substep, resume = { visit = r.visit, substep = r.substep } })
end

local function settle(env, extras, a)
  if not journal.CROP_KINDS[a.kind] then return result("error", "action_busy") end
  if a.kind == "harvest" and a.layer == "second" and env.d.pose.y == CRUISE_Y then
    local stop = descend(env)
    if stop then return stop end
    return result("continue", nil, where(env, { replay = true }))
  end
  if a.kind == "plant_pending" then return settlePlant(env, a) end
  return settleHarvest(env, extras, a)
end

-- One bounded step of the visit at `site`. extras.beforeCut(ctx, site, info) -> Result runs for an
-- immature age crop (continue: look again; ok: the visit goes on without a cut; anything else is
-- returned as it is); extras.afterCut(ctx, site, layer) -> Result runs after a cut this call
-- confirmed, once its state is saved (a result other than ok or continue is returned).
function M.step(ctx, site, extras)
  local env, bad = open(ctx, site)
  if not env then return bad end
  if extras ~= nil and type(extras) ~= "table" then return badState("extras") end
  bad = adopt(env)
  if bad then return bad end
  local a = env.d.action
  if a ~= nil then
    if not env.j.drained then env.j:drain() end
    return settle(env, extras, a)
  end
  local family = env.profile.family
  if family == "age" then return stepAge(env, extras) end
  if family == "fruit" then return stepFruit(env, extras) end
  return stepColumn(env, extras)
end

-- After a restart or a pose recovery: settle the outstanding crop action of this visit from the
-- field, after the queued turtle calls have landed. ok when nothing is outstanding; otherwise the
-- result of the step that settles it (a dock action is left alone).
function M.recover(ctx, site)
  local env, bad = open(ctx, site)
  if not env then return bad end
  bad = adopt(env)
  if bad then return bad end
  env.j:drain()
  local a = env.d.action
  if a == nil then return result("ok") end
  if not journal.CROP_KINDS[a.kind] then return result("ok", nil, { foreign = true }) end
  return settle(env, nil, a)
end

return M
