-- Route turtle built-in shapes: digBox, buildBox and followVein, all relative to the pose
-- the turtle has when the step first starts (forward = its facing, right = clockwise,
-- up = +y). route_job owns the job state; it keeps a shape's progress (start pose, index
-- into the stop list, counts, skipped cells) and saves it before every stop, so a reboot
-- resumes the shape exactly: no cell is dug twice and no move is repeated.
--
-- Safety: every dig re-inspects the block live and never digs a protected one (it is
-- skipped and recorded); digBox and followVein refuse to run without the job's allowDig;
-- nothing moves on an unknown pose (every move goes through the route_pose journal). A
-- blocked cell is routed around inside the box plus a one-cell margin, never further;
-- cells outside the box are never dug.
--
-- Supply and deposit: a build stop without its item calls r.restock, a dig with no free
-- slot calls r.unload (route_supply, installed by route_job); both come back to the exact
-- pose and facing, and the stop re-inspects before acting. Clean entry point: run(r, step,
-- progress) continues from progress.index with the turtle anywhere inside the box plus
-- margin, normally back at the pose it had when it left.
local route_travel = require("src.lib.route_travel")
local move = require("src.lib.route_shape_move")
local route_steps = require("src.lib.route_steps")
local route_util = require("src.lib.route_util")
local route_blueprint = require("src.lib.route_blueprint")
local route_vein = require("src.lib.route_vein")

local M = {}

-- blueprint runs like buildBox over route_blueprint.plan (route_library puts the blueprint
-- into the resolved step as s.bp).
M.KINDS = { digBox = true, buildBox = true, followVein = true, blueprint = true }
M.MAX_EXTENT = 64
M.MAX_CELLS = 4096
M.MAX_VEIN_BLOCKS = 512
M.MAX_VEIN_DISTANCE = 32
-- Fuel estimate = planned moves (stops, including the way back to the start) times this
-- factor, rounded up. The plan is exact for an unobstructed box; the extra quarter covers
-- detours around protected or blocked cells. followVein plans 2 moves per block (in and
-- back out along the cleared cells).
M.FUEL_FACTOR = 1.25
M.BUILD_KINDS = { fill = true, walls = true, floor = true }

local DIRS = route_util.DIRS
local lkey, same, here, skip = move.lkey, move.same, move.here, move.skip
local goTo, stepTo, clearDir, poseFailure, yield = move.goTo, move.stepTo, move.clearDir, move.poseFailure, move.yield
local fromTriple, walkStack, faceStart = move.fromTriple, move.walkStack, move.faceStart
local isInt = route_util.isInt
local copy = route_util.copy
local fail = route_steps.fail
local save = route_steps.save
local itemMatches = route_util.itemMatches

-- Validation ---------------------------------------------------------------------------

local function extent(v)
  return isInt(v) and v >= 1 and v <= M.MAX_EXTENT
end

-- nil, or an error for a resolved shape step of job.
function M.check(s, job)
  local k = s.k
  if k == "blueprint" then
    return not route_blueprint.valid(s.bp) and "bad blueprint " .. tostring(s.name) or nil
  end
  if (k == "digBox" or k == "followVein") and job.allowDig ~= true then
    return k .. " needs allowDig"
  end
  if k == "followVein" then
    if not route_util.validItem(s.match) then
      return "followVein needs match (an item name or #tag)"
    elseif not (isInt(s.maxBlocks) and s.maxBlocks >= 1 and s.maxBlocks <= M.MAX_VEIN_BLOCKS) then
      return "followVein maxBlocks must be 1 to " .. M.MAX_VEIN_BLOCKS
    elseif not (isInt(s.maxDistance) and s.maxDistance >= 1 and s.maxDistance <= M.MAX_VEIN_DISTANCE) then
      return "followVein maxDistance must be 1 to " .. M.MAX_VEIN_DISTANCE
    end
    return nil
  end
  local up = isInt(s.up) and math.abs(s.up) or nil
  if not (extent(s.forward) and extent(s.right) and up and extent(up)) then
    return k .. " extents must be 1 to " .. M.MAX_EXTENT
  end
  if s.forward * s.right * up > M.MAX_CELLS then
    return k .. " is larger than " .. M.MAX_CELLS .. " cells"
  end
  if k == "buildBox" then
    if s.up < 1 then
      return "buildBox builds upward (up >= 1)"
    elseif not route_util.validItem(s.item) then
      return "buildBox needs item (an item name or #tag)"
    elseif s.kind ~= nil and not M.BUILD_KINDS[s.kind] then
      return "buildBox kind must be fill, walls or floor"
    elseif s.hollow ~= nil and type(s.hollow) ~= "boolean" then
      return "buildBox hollow must be true or false"
    end
  end
  return nil
end

-- Geometry -----------------------------------------------------------------------------
-- Local cells are { fw, rt, h }: forward, right and up from the start pose.

-- Lowest and highest layer of a box step.
local function layers(s)
  if s.up < 0 then
    return s.up + 1, 0
  end
  return 0, s.up - 1
end

local function isBox(s, p)
  local lo, hi = layers(s)
  return p.fw >= 1 and p.fw <= s.forward and p.rt >= 0 and p.rt < s.right and p.h >= lo and p.h <= hi
end

local plan

local function inBounds(s, p)
  if s.k == "blueprint" then
    return route_blueprint.inBounds(plan(s), p)
  end
  local lo, hi = layers(s)
  return p.fw >= 0 and p.fw <= s.forward + 1 and p.rt >= -1 and p.rt <= s.right and p.h >= lo - 1 and p.h <= hi + 1
end

M.toWorld = move.toWorld

-- Whether buildBox places a block in cell (fw, rt, h).
local function builds(s, fw, rt, h)
  local kind = s.kind or "fill"
  if kind == "floor" then
    return h == 0
  end
  local side = fw == 1 or fw == s.forward or rt == 0 or rt == s.right - 1
  if kind == "walls" then
    return side
  elseif s.hollow then
    return side or h == 0 or h == s.up - 1
  end
  return true
end

-- Plans ----------------------------------------------------------------------------------
-- A plan is a list of stops, each one move from the one before (the first is one move from
-- the start). A stop may say what to do there: dig up/down (digBox) or placeDown (buildBox).
-- The last stop is the start cell.

-- Serpentine over the forward x right rectangle, from the near corner.
local function snake(s)
  local out = {}
  for rt = 0, s.right - 1 do
    for i = 1, s.forward do
      out[#out + 1] = { fw = rt % 2 == 0 and i or s.forward + 1 - i, rt = rt }
    end
  end
  return out
end

local function reversed(list)
  local out = {}
  for i = #list, 1, -1 do
    out[#out + 1] = list[i]
  end
  return out
end

local addStop, lineTo = move.addStop, move.lineTo

-- digBox: layers in groups of three; the turtle travels the middle layer of each group (the
-- nearer one of a group of two) and digs up and down, so one pass clears three layers.
local function digPlan(s)
  local sign, n = s.up > 0 and 1 or -1, math.abs(s.up)
  local order = snake(s)
  local stops, cur, g = {}, { fw = 0, rt = 0, h = 0 }, 0
  for first = 0, n - 1, 3 do
    g = g + 1
    local size = math.min(3, n - first)
    local travel = sign * (size == 3 and first + 1 or first)
    local function inGroup(h)
      local i = h * sign
      return i >= first and i < first + size
    end
    local function mark(stop)
      stop.up = inGroup(stop.h + 1) or nil
      stop.down = inGroup(stop.h - 1) or nil
    end
    local cells = g % 2 == 1 and order or reversed(order)
    cur = lineTo(stops, cur, { fw = cells[1].fw, rt = cells[1].rt, h = cur.h }, { "fw", "rt" })
    cur = lineTo(stops, cur, { fw = cells[1].fw, rt = cells[1].rt, h = travel }, { "h" })
    mark(stops[#stops])
    for k = 2, #cells do
      mark(addStop(stops, cells[k].fw, cells[k].rt, travel))
    end
    cur = { fw = cells[#cells].fw, rt = cells[#cells].rt, h = travel }
  end
  lineTo(stops, cur, { fw = 0, rt = 0, h = 0 }, { "h", "rt", "fw" })
  return stops
end

-- buildBox: layer by layer from below, moving one above the layer and placing down.
local function buildPlan(s)
  local order = snake(s)
  local stops, cur, n = {}, { fw = 0, rt = 0, h = 0 }, 0
  for h = 0, s.up - 1 do
    local any = false
    for _, c in ipairs(order) do
      any = any or builds(s, c.fw, c.rt, h)
    end
    if any then
      n = n + 1
      local cells = n % 2 == 1 and order or reversed(order)
      cur = lineTo(stops, cur, { fw = cur.fw, rt = cur.rt, h = h + 1 }, { "h" })
      cur = lineTo(stops, cur, { fw = cells[1].fw, rt = cells[1].rt, h = h + 1 }, { "fw", "rt" })
      stops[#stops].place = builds(s, cells[1].fw, cells[1].rt, h) or nil
      for k = 2, #cells do
        addStop(stops, cells[k].fw, cells[k].rt, h + 1).place = builds(s, cells[k].fw, cells[k].rt, h) or nil
      end
      cur = { fw = cells[#cells].fw, rt = cells[#cells].rt, h = h + 1 }
    end
  end
  lineTo(stops, cur, { fw = 0, rt = 0, h = 0 }, { "fw", "rt", "h" })
  return stops
end

-- Plans per resolved step table (steps are stable for a run; weak keys free them after).
local plans = setmetatable({}, { __mode = "k" })

function plan(s)
  local p = plans[s]
  if not p then
    p = s.k == "digBox" and digPlan(s) or s.k == "blueprint" and route_blueprint.plan(s.bp) or buildPlan(s)
    plans[s] = p
  end
  return p
end

-- Ordered cells the shape works on, as offsets { dx, dy, dz } in dock axes for a start pose
-- facing 0 (forward = -dz, right = +dx, up = +dy); M.toWorld places them for another
-- facing. followVein has no fixed order: it gives an empty list.
function M.cells(kind, s)
  if kind == "followVein" then
    return {}
  end
  local out, seen = {}, {}
  local function add(fw, rt, h)
    local p = { fw = fw, rt = rt, h = h }
    local k = lkey(p)
    if not seen[k] and (kind ~= "digBox" or isBox(s, p)) then
      seen[k] = true
      out[#out + 1] = { dx = rt, dy = h, dz = -fw }
    end
  end
  for _, stop in ipairs(plan(s)) do
    if kind == "digBox" then
      add(stop.fw, stop.rt, stop.h)
      if stop.up then
        add(stop.fw, stop.rt, stop.h + 1)
      end
      if stop.down then
        add(stop.fw, stop.rt, stop.h - 1)
      end
    elseif stop.place then
      add(stop.fw, stop.rt, stop.h - 1)
    end
  end
  return out
end

-- Moves to finish the shape, fuel factor included; it ends at its start pose. from: a stop
-- index (1 or nil = from the start), or the shape's progress with `at` the turtle's pose
-- (dock axes). With progress it is what the rest needs from there: digBox/buildBox from
-- progress.index plus any extra way to that stop; followVein the unclaimed blocks plus the
-- way back along the claimed ones (and out again first when parked). The guards inside the
-- shape and route_job's resume pre-check both use this, so they ask for the same fuel.
function M.estimate(s, from, at)
  local prog = type(from) == "table" and from or nil
  if s.k == "followVein" then
    local depth = prog and #prog.stack - 1 or 0
    return math.ceil(2 * (s.maxBlocks - (prog and prog.n or 0)) * M.FUEL_FACTOR) + depth * (prog and prog.parked and 2 or 1)
  end
  local stops = plan(s)
  local index = prog and prog.index or from or 1
  local moves = math.ceil(math.max(0, #stops - index + 1) * M.FUEL_FACTOR)
  if prog and at and stops[index] then
    moves = moves + math.max(0, move.distance(move.toLocal(prog.start, at), stops[index]) - 1)
  end
  return moves
end

-- What the rest of the shape needs from the current pose, with the fuel margin.
local function need(sh)
  return M.estimate(sh.step, sh.prog, sh.r.ctx.pose:get()) + (sh.r.cfg.fuelMargin or 0)
end

-- Progress ---------------------------------------------------------------------------

-- Fresh progress for a shape starting at pose start (dock axes).
function M.newProgress(s, start)
  local p = { start = { x = start.x, y = start.y, z = start.z, f = start.f }, index = 1, dug = 0, placed = 0, skipped = {} }
  if s.k == "followVein" then
    p.stack, p.n = { { 0, 0, 0 } }, 0
  end
  return p
end

local function count(v)
  return isInt(v) and v >= 0
end

local function validTriple(c)
  return type(c) == "table" and isInt(c[1]) and isInt(c[2]) and isInt(c[3])
end

function M.validProgress(p)
  if type(p) ~= "table" or type(p.start) ~= "table" then
    return false
  end
  local st = p.start
  if not (isInt(st.x) and isInt(st.y) and isInt(st.z) and isInt(st.f) and st.f >= 0 and st.f <= 3) then
    return false
  end
  if not (isInt(p.index) and p.index >= 1 and (p.sub == nil or (isInt(p.sub) and p.sub >= 1))
    and count(p.dug) and count(p.placed) and route_util.isList(p.skipped) and (p.n == nil or count(p.n))
    and (p.parked == nil or p.parked == true)) then
    return false
  end
  for _, c in ipairs(p.skipped) do
    if not (type(c) == "table" and isInt(c.x) and isInt(c.y) and isInt(c.z) and type(c.reason) == "string"
      and (c.name == nil or type(c.name) == "string")) then
      return false
    end
  end
  if p.stack ~= nil then
    if not route_util.isList(p.stack) or #p.stack == 0 then
      return false
    end
    for _, c in ipairs(p.stack) do
      if not validTriple(c) then
        return false
      end
    end
  end
  return true
end

-- Running ------------------------------------------------------------------------------
-- sh, the shape run: { r, step, prog, blocked, skippedAt, canDig, inBounds, recordsProtected }
-- (see route_shape_move).

-- digBox stop: reach it (clearing it), then dig up/down. A stop that cannot be reached is
-- skipped; its up/down cells are then visited one by one (progress.sub) instead.
local function digStop(sh, stop)
  local extra = {}
  if stop.up then
    extra[#extra + 1] = { fw = stop.fw, rt = stop.rt, h = stop.h + 1, dir = "up" }
  end
  if stop.down then
    extra[#extra + 1] = { fw = stop.fw, rt = stop.rt, h = stop.h - 1, dir = "down" }
  end
  local reached, f = false, nil
  if sh.prog.sub == nil then
    reached, f = goTo(sh, stop)
  end
  if reached == nil then
    return false, f
  end
  if reached then
    for _, c in ipairs(extra) do
      local ok, ff = clearDir(sh, c.dir, c)
      if not ok then
        return ok, ff
      end
    end
    return true
  end
  if isBox(sh.step, stop) then
    local ok, ff = skip(sh, stop, nil, "unreachable")
    if not ok then
      return ok, ff
    end
  end
  for j = sh.prog.sub or 1, #extra do
    sh.prog.sub = j
    local ok, ff = save(sh.r)
    if not ok then
      return ok, ff
    end
    local there, gf = goTo(sh, extra[j])
    if there == nil then
      return false, gf
    elseif not there then
      local sk, sf = skip(sh, extra[j], nil, "unreachable")
      if not sk then
        return sk, sf
      end
    end
  end
  return true
end

-- What the rest of a build needs from stop index on: { [item] = count }.
local function buildNeeds(sh, index)
  local out = {}
  local stops = plan(sh.step)
  for i = index, #stops do
    local item = stops[i].place and (stops[i].item or sh.step.item)
    if item then
      out[item] = (out[item] or 0) + 1
    end
  end
  return out
end

-- buildBox/blueprint stop: reach it, then place the cell below (the stop's item for a
-- blueprint). An occupied cell holding the item counts as done; anything else is skipped,
-- never dug, except that a blueprint whose job allows digging clears an unprotected wrong
-- block first. Without the item the supply hook (r.restock) fetches it first.
local function buildStop(sh, stop)
  local reached, f = goTo(sh, stop)
  if reached == nil then
    return false, f
  end
  if not stop.place then
    return true
  end
  local below = { fw = stop.fw, rt = stop.rt, h = stop.h - 1 }
  if not reached then
    return skip(sh, below, nil, "unreachable")
  end
  local r, item = sh.r, stop.item or sh.step.item
  local t = r.ctx.turtle
  for _ = 0, r.cfg.patternRetries do
    local solid, info = t.inspectDown()
    if solid then
      sh.blocked[lkey(below)] = true
      if itemMatches(info, item) then
        return true
      end
      local protected = route_travel.isProtected(info, r.ctx.cfg)
      if sh.step.k ~= "blueprint" or r.job.allowDig ~= true or protected then
        return skip(sh, below, info.name, protected and "protected" or "occupied")
      end
      local ok, cf = clearDir(sh, "down", below) -- re-inspects live, never a protected block
      if not ok or t.inspectDown() then
        return ok, cf -- failed, or skipped and recorded by clearDir
      end
      sh.blocked[lkey(below)] = nil
    end
    local slot = route_steps.findSlot(t, item)
    if not slot and type(r.restock) == "function" then
      local ok, rf = r.restock(buildNeeds(sh, sh.prog.index), { require = item, finish = need(sh) })
      if not ok then
        return route_steps.tripFailure(rf, "out_of_items", true)
      end
      slot = route_steps.findSlot(t, item)
    end
    if not slot then
      return fail("out_of_items", { item = item })
    end
    t.select(slot)
    if t.placeDown() then
      sh.blocked[lkey(below)] = true
      sh.prog.placed = sh.prog.placed + 1
      r.worked = true
      return true
    end
    r.sleep(r.cfg.patternWait) -- an entity in the cell
  end
  return skip(sh, below, nil, "place_failed")
end

local ORIGIN = { fw = 0, rt = 0, h = 0 }

-- The local cell a shape ends in: its plan's last stop for a blueprint (it may end above
-- its start column, route_blueprint.endCell), the start for the others.
local function endCell(s)
  if s.k ~= "blueprint" then
    return ORIGIN
  end
  local stops = plan(s)
  return stops[#stops]
end

-- The pose (dock axes) where shape s started at pose start ends, with the start facing.
-- The return check, parking and the fuel estimate (route_fuel) all use it.
function M.endPose(s, start)
  local p = move.toWorld(start, endCell(s))
  p.f = start.f
  return p
end

-- Parks the turtle at its end cell (endCell; the start except for some blueprints) and
-- start facing after a fuel stop: a box goes back through the box plus margin, a vein
-- walks back along its stack (kept, with parked set, so resume walks out again). Moves
-- away from the start are refused by the fuel reserve in route_shape_move.enter. True
-- when the turtle ended there.
local function park(sh)
  local prog, ok = sh.prog, nil
  if sh.step.k == "followVein" then
    local onStack = false
    for _, c in ipairs(prog.stack) do
      onStack = onStack or same(here(sh), fromTriple(c))
    end
    if not onStack then
      return false -- next to the top after a pop: the normal resume steps back on
    end
    prog.parked = true
    ok = save(sh.r) and walkStack(sh, 1)
  else
    ok = goTo(sh, endCell(sh.step))
  end
  return ok == true and faceStart(sh) == true
end

local function runBox(sh)
  local stops, prog = plan(sh.step), sh.prog
  if not inBounds(sh.step, here(sh)) then
    return fail("cannot_resume", { detail = "outside the shape" })
  end
  local doStop = sh.step.k == "digBox" and digStop or buildStop
  for i = prog.index, #stops do
    if route_steps.aborted(sh.r) then
      return fail("aborted")
    end
    if i % 64 == 0 then
      yield(sh.r) -- skipped stops make no turtle calls, which would otherwise yield
    end
    if i ~= prog.index then
      prog.index, prog.sub = i, nil
      local ok, f = save(sh.r)
      if not ok then
        return ok, f
      end
    end
    -- Fuel guard: the rest of the plan (it ends at the start) plus any extra way to this
    -- stop, plus the margin. It is at least the way home; run() parks the turtle there.
    local level = move.fuel(sh.r)
    if level and level < need(sh) then
      return fail("shape_low_fuel")
    end
    local ok, f = doStop(sh, stops[i])
    if not ok then
      return ok, f
    end
  end
  return true
end

local function result(prog)
  return { dug = prog.dug, placed = prog.placed, skipped = copy(prog.skipped) }
end

-- Runs (or continues) shape step s from progress (route_job's job state, saved through
-- r.save). r: the route_job run (ctx, job, cfg, sleep, save, worked, logSkipped?).
-- Returns true, result, or false, failure with failure.result. result = { dug, placed,
-- skipped = { { x, y, z, name?, reason } } } in dock axes.
function M.run(r, s, progress)
  local pose = r.ctx.pose
  if not (pose and pose:known()) then
    return fail("unknown_pose", { result = result(progress) })
  end
  if (s.k == "digBox" or s.k == "followVein") and r.job.allowDig ~= true then
    return fail("dig_not_allowed", { result = result(progress) })
  end
  local sh = { r = r, step = s, prog = progress, blocked = {}, skippedAt = {},
    need = function(self)
      return need(self)
    end,
    inBounds = function(p)
      return s.k ~= "followVein" and inBounds(s, p)
    end,
    recordsProtected = function(p)
      return s.k == "digBox" and isBox(s, p)
    end }
  for _, c in ipairs(progress.skipped) do
    sh.skippedAt[c.x .. "," .. c.y .. "," .. c.z] = true
  end
  local ok, f
  if s.k == "followVein" then
    -- Only cells the vein claimed (on the stack) may be dug, e.g. sand that fell back in.
    sh.canDig = function(p)
      for _, c in ipairs(progress.stack) do
        if c[1] == p.fw and c[2] == p.rt and c[3] == p.h then
          return true
        end
      end
      return false
    end
    ok, f = route_vein.run(sh)
  else
    sh.canDig = function(p)
      return s.k == "digBox" and isBox(s, p)
    end
    ok, f = runBox(sh)
  end
  if ok then
    local stop, now = M.endPose(s, progress.start), pose:get()
    if not (now.x == stop.x and now.y == stop.y and now.z == stop.z) then
      ok, f = fail("shape_not_returned")
    else
      ok, f = faceStart(sh)
    end
  end
  if not ok and (f.reason == "shape_low_fuel" or f.reason == "no_fuel") and pose:known() then
    -- Never stranded without progress: park at the start if the fuel allows, keep the
    -- progress either way (resumable), and report what resume will ask for.
    f.reason = "shape_low_fuel"
    f.atStart = park(sh)
    f.fuel, f.need = move.fuel(r), need(sh)
  end
  if not ok then
    f.result = result(progress)
    return false, f
  end
  return true, result(progress)
end

return M
