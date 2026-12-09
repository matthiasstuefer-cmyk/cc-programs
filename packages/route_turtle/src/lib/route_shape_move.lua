-- Route turtle shape movement (route_shapes): moving one cell, routing inside the box plus
-- a one-cell margin, digging a cell live and recording skipped cells. Shared by the box and
-- vein runners so the safety order lives in one place: every dig re-inspects the block,
-- checks the shape may dig that cell, then that it is not protected, and only then digs.
-- Requires no route_library or route_job (no cycle).
--
-- sh, the shape run: { r (route_job run), step, prog (progress in job state), blocked (local
-- key -> true), skippedAt (world key -> true, seeded from prog.skipped), canDig(p),
-- inBounds(p), recordsProtected(p) }. Local cells are { fw, rt, h } from prog.start.
local route_travel = require("src.lib.route_travel")
local route_steps = require("src.lib.route_steps")
local route_util = require("src.lib.route_util")

local M = {}
-- Replans of one route inside the box before the target cell is skipped.
M.MAX_REPLANS = 16
-- Digs of one cell for sand or gravel that keeps falling in.
M.MAX_FALLING = 16
-- Fuel kept above the way home (Manhattan distance to the start) on every move away from
-- the start, for a detour on the way back.
M.FUEL_SLACK = 2

local DIRS = route_util.DIRS
local copy = route_util.copy
local save = route_steps.save
-- Dock-axis vectors per facing.
local VEC = route_util.VEC
local ORIGIN = { fw = 0, rt = 0, h = 0 }
local NEIGHBOURS = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }

function M.lkey(p)
  return p.fw .. "," .. p.rt .. "," .. p.h
end
local lkey = M.lkey

function M.same(a, b)
  return a.fw == b.fw and a.rt == b.rt and a.h == b.h
end
local same = M.same

function M.distance(a, b)
  return math.abs(a.fw - b.fw) + math.abs(a.rt - b.rt) + math.abs(a.h - b.h)
end

function M.addStop(stops, fw, rt, h)
  local stop = { fw = fw, rt = rt, h = h }
  stops[#stops + 1] = stop
  return stop
end

-- Plan helper: unit moves (stops) from cur to goal, one axis after the other in order;
-- returns the goal.
function M.lineTo(stops, cur, goal, order)
  local p = { fw = cur.fw, rt = cur.rt, h = cur.h }
  for _, axis in ipairs(order) do
    for _ = 1, math.abs(goal[axis] - p[axis]) do
      p[axis] = p[axis] + (goal[axis] > p[axis] and 1 or -1)
      M.addStop(stops, p.fw, p.rt, p.h)
    end
  end
  return p
end

function M.toWorld(start, p)
  local fv, rv = VEC[start.f], VEC[(start.f + 1) % 4]
  return { x = start.x + p.fw * fv.x + p.rt * rv.x, y = start.y + p.h, z = start.z + p.fw * fv.z + p.rt * rv.z }
end

function M.toLocal(start, a)
  local fv, rv = VEC[start.f], VEC[(start.f + 1) % 4]
  local dx, dz = a.x - start.x, a.z - start.z
  return { fw = dx * fv.x + dz * fv.z, rt = dx * rv.x + dz * rv.z, h = a.y - start.y }
end

-- Fuel left, or nil when the turtle needs none.
function M.fuel(r)
  local level = r.ctx.turtle.getFuelLevel()
  return type(level) == "number" and level or nil
end

function M.yield(r)
  if type(r.ctx.yield) == "function" then
    r.ctx.yield()
  else
    os.queueEvent("route_yield")
    os.pullEvent("route_yield")
  end
end

function M.here(sh)
  return M.toLocal(sh.prog.start, sh.r.ctx.pose:get())
end

-- The failure for a refused pose operation, or nil when the move was just obstructed.
function M.poseFailure(r, why)
  local pose = r.ctx.pose
  if not pose:known() or why == "unknown_pose" or why == "pending_recovery" then
    return { reason = "unknown_pose" }
  elseif why == "save_failed" then
    return { reason = "save_failed" }
  end
  local fuel = r.ctx.turtle.getFuelLevel()
  if type(fuel) == "number" and fuel <= 0 then
    return { reason = "no_fuel" }
  end
  return nil
end

-- Records a skipped cell once: saved in progress first, then logged, so a reboot never
-- logs it twice.
function M.skip(sh, p, name, reason)
  local w = M.toWorld(sh.prog.start, p)
  local k = w.x .. "," .. w.y .. "," .. w.z
  if sh.skippedAt[k] then
    return true
  end
  sh.skippedAt[k] = true
  local cell = { x = w.x, y = w.y, z = w.z, name = name, reason = reason }
  local list = sh.prog.skipped
  list[#list + 1] = cell
  local ok, f = save(sh.r)
  if not ok then
    return ok, f
  end
  if type(sh.r.logSkipped) == "function" then
    sh.r.logSkipped(copy(cell))
  end
  return true
end

-- Before a dig: true when a slot is free for what it drops. Otherwise the deposit hook
-- (r.unload, route_supply) unloads and brings the turtle back to the same pose and facing:
-- "trip" (the caller re-inspects before digging), or false, failure (the shape's own
-- resumable reason: inventory_full, or shape_low_fuel when the trip lacks fuel).
function M.room(sh)
  local r = sh.r
  if route_steps.emptySlot(r.ctx.turtle) or type(r.unload) ~= "function" then
    return true
  end
  local ok, f = r.unload({ finish = sh:need() })
  if not ok then
    return route_steps.tripFailure(f, "inventory_full", true)
  end
  return "trip"
end

-- Digs the block in dir (cell p) until it is air: re-inspected live every time, never a
-- protected block. Returns true (cleared or skipped), or false, failure.
function M.clearDir(sh, dir, p)
  local t, d = sh.r.ctx.turtle, DIRS[dir]
  for _ = 1, M.MAX_FALLING do
    local solid, info = t[d.inspect]()
    if not solid then
      return true
    end
    if route_travel.isProtected(info, sh.r.ctx.cfg) then
      return M.skip(sh, p, info.name, "protected")
    end
    local room, rf = M.room(sh)
    if not room then
      return false, rf
    elseif room ~= "trip" then -- after a trip the loop inspects again first
      if not t[d.dig]() then
        return M.skip(sh, p, info.name, "unbreakable")
      end
      sh.prog.dug = sh.prog.dug + 1
      sh.r.worked = true
    end
  end
  return M.skip(sh, p, nil, "keeps_refilling")
end

-- Moves from the current cell into the adjacent cell p, digging it first when the shape may
-- (re-inspected live, never protected). Returns "ok", "blocked", "protected", name, or
-- "fail", failure.
function M.enter(sh, p)
  local r = sh.r
  local t, pose = r.ctx.turtle, r.ctx.pose
  local cur = M.here(sh)
  local dir, op
  if p.h ~= cur.h then
    dir = p.h > cur.h and "up" or "down"
    op = dir
  else
    local dfw, drt = p.fw - cur.fw, p.rt - cur.rt
    local turn = dfw == 1 and 0 or drt == 1 and 1 or dfw == -1 and 2 or 3
    local ok, why = pose:face((sh.prog.start.f + turn) % 4)
    if not ok then
      return "fail", M.poseFailure(r, why) or { reason = "turn_failed" }
    end
    dir, op = "front", "forward"
  end
  -- Fuel reserve: a move away from the start must leave enough to get back. Moves toward the
  -- start are always allowed (parking needs them).
  local fuel, home = M.fuel(r), M.distance(p, ORIGIN)
  if fuel and home > M.distance(cur, ORIGIN) and fuel - 1 < home + M.FUEL_SLACK then
    return "fail", { reason = "shape_low_fuel" }
  end
  local d = DIRS[dir]
  local digs, waits = 0, 0
  for _ = 1, M.MAX_FALLING + r.cfg.patternRetries + 1 do
    local solid, info = t[d.inspect]()
    if solid then
      if not sh.canDig(p) or digs >= M.MAX_FALLING then
        return "blocked"
      elseif route_travel.isProtected(info, r.ctx.cfg) then
        return "protected", info.name
      end
      local room, rf = M.room(sh)
      if not room then
        return "fail", rf
      elseif room ~= "trip" then -- after a trip (same pose and facing) the next round inspects again
        if not t[d.dig]() then
          return "blocked"
        end
        digs = digs + 1
        sh.prog.dug = sh.prog.dug + 1
        r.worked = true
      end
    else
      local moved, why = pose[op](pose)
      if moved then
        r.worked = true
        return "ok"
      end
      local f = M.poseFailure(r, why)
      if f then
        return "fail", f
      end
      waits = waits + 1 -- something in the way that is not a block: an entity
      if waits > r.cfg.patternRetries then
        return "blocked"
      end
      r.sleep(r.cfg.patternWait)
    end
  end
  return "blocked"
end

-- Shortest path (excluding from) to `to` through cells inside the box plus margin that are
-- not known to be blocked, or nil.
local function route(sh, from, to)
  if sh.blocked[lkey(to)] or not sh.inBounds(to) then
    return nil
  end
  local prev = { [lkey(from)] = false }
  local queue, head = { from }, 1
  while head <= #queue do
    local c = queue[head]
    head = head + 1
    if head % 256 == 0 then
      M.yield(sh.r)
    end
    for _, d in ipairs(NEIGHBOURS) do
      local n = { fw = c.fw + d[1], rt = c.rt + d[2], h = c.h + d[3] }
      local k = lkey(n)
      if prev[k] == nil and sh.inBounds(n) and not sh.blocked[k] then
        prev[k] = c
        if same(n, to) then
          local path, x = {}, n
          while prev[lkey(x)] do
            table.insert(path, 1, x)
            x = prev[lkey(x)]
          end
          return path
        end
        queue[#queue + 1] = n
      end
    end
  end
  return nil
end

function M.adjacent(a, b)
  return M.distance(a, b) == 1
end

-- Goes to cell `to` inside the box plus margin. Returns true (there), false (unreachable:
-- skip it), or nil, failure.
function M.goTo(sh, to)
  for _ = 1, M.MAX_REPLANS do
    local cur = M.here(sh)
    if same(cur, to) then
      return true
    end
    local path = M.adjacent(cur, to) and not sh.blocked[lkey(to)] and { to } or route(sh, cur, to)
    if not path then
      return false
    end
    for _, p in ipairs(path) do
      local res, extra = M.enter(sh, p)
      if res == "fail" then
        return nil, extra
      elseif res ~= "ok" then
        sh.blocked[lkey(p)] = true
        if res == "protected" and sh.recordsProtected(p) then
          local ok, f = M.skip(sh, p, extra, "protected")
          if not ok then
            return nil, f
          end
        end
        break
      end
    end
  end
  return same(M.here(sh), to)
end

-- Steps into the adjacent (or current) cell p. true, false (blocked), or nil, failure.
function M.stepTo(sh, p)
  local cur = M.here(sh)
  if same(cur, p) then
    return true
  elseif not M.adjacent(cur, p) then
    return nil, { reason = "cannot_resume", detail = "away from the vein" }
  end
  local res, extra = M.enter(sh, p)
  if res == "fail" then
    return nil, extra
  end
  return res == "ok"
end

function M.fromTriple(c)
  return { fw = c[1], rt = c[2], h = c[3] }
end
local fromTriple = M.fromTriple

-- Turns back to the start facing: true, or false, failure.
function M.faceStart(sh)
  local ok, why = sh.r.ctx.pose:face(sh.prog.start.f)
  if not ok then
    return false, M.poseFailure(sh.r, why) or { reason = "turn_failed" }
  end
  return true
end

-- Walks along the stack (cleared cells) from the current cell to stack index target.
function M.walkStack(sh, target)
  local stack, at = sh.prog.stack, nil
  local cur = M.here(sh)
  for j, c in ipairs(stack) do
    if same(cur, fromTriple(c)) then
      at = j
    end
  end
  if not at then
    return route_steps.fail("cannot_resume", { detail = "away from the vein" })
  end
  local dir = target >= at and 1 or -1
  for j = at + dir, target, dir do
    local there, f = M.stepTo(sh, fromTriple(stack[j]))
    if there == nil then
      return false, f
    elseif not there then
      return route_steps.fail("shape_blocked", { detail = "cannot walk along the vein" })
    end
  end
  return true
end

return M
