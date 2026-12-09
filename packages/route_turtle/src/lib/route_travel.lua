-- Travel to a goal pose over the route map, handling routes that are suddenly blocked.
-- Plans with route_path, executes action by action, and replans from the current pose
-- after every disruption. A blocked step is diagnosed (entity, turtle, block), waited on,
-- detoured around, dug only when the job allows it and the block is not protected, or
-- reported. The turtle never acts on an unknown pose and never backs out of a dead end:
-- it always stands in a cell it reached by a successful move.
local route_path = require("src.lib.route_path")
local route_util = require("src.lib.route_util")

local M = {}

M.DEFAULTS = {
  entityRetries = 5,
  entityWait = 1,
  turtleRetries = 3,
  turtleWait = 10,
  blockWait = 3,
  maxReplans = 8,
  digCost = 20,
  -- Seconds a cell stays blocked when the cause was an entity, another turtle or nothing
  -- the turtle could identify (a block stays blocked for route_map's blockedTtl).
  entityBlockedTtl = 30,
  protectedPrefixes = { "computercraft:" },
  protectedSubstrings = { "chest", "barrel", "shulker_box" },
  protectedNames = {},
  protectedTags = { "c:chests", "c:barrels", "c:shulker_boxes" },
}

local VEC = route_util.VEC

-- Turtle functions per movement action.
local DIRS = {
  forward = { inspect = "inspect", dig = "dig", attack = "attack" },
  up = { inspect = "inspectUp", dig = "digUp", attack = "attackUp" },
  down = { inspect = "inspectDown", dig = "digDown", attack = "attackDown" },
}

local TURTLE_PREFIX = "computercraft:turtle"

-- Pose failures that mean the pose cannot be trusted for the next action.
local POSE_LOST = { unknown_pose = true, pending_recovery = true }

local copy = route_util.copy
local isInt = route_util.isInt

local function settings(cfg)
  local out = {}
  for k, v in pairs(M.DEFAULTS) do
    out[k] = v
  end
  for k, v in pairs(cfg or {}) do
    out[k] = v
  end
  return out
end

local hasTag = route_util.hasTag
M.hasTag = hasTag

-- True when the block must never be dug. A block without a readable name is protected:
-- the turtle does not dig what it cannot identify.
function M.isProtected(info, cfg)
  cfg = cfg or {}
  if type(info) ~= "table" or type(info.name) ~= "string" then
    return true
  end
  local name = info.name
  for _, prefix in ipairs(cfg.protectedPrefixes or M.DEFAULTS.protectedPrefixes) do
    if name:sub(1, #prefix) == prefix then
      return true
    end
  end
  for _, part in ipairs(cfg.protectedSubstrings or M.DEFAULTS.protectedSubstrings) do
    if name:find(part, 1, true) then
      return true
    end
  end
  for _, exact in ipairs(cfg.protectedNames or M.DEFAULTS.protectedNames) do
    if name == exact then
      return true
    end
  end
  for _, tag in ipairs(cfg.protectedTags or M.DEFAULTS.protectedTags) do
    if hasTag(info.tags, tag) then
      return true
    end
  end
  return false
end

local function targetCell(pos, action)
  if action == "up" then
    return { x = pos.x, y = pos.y + 1, z = pos.z }
  elseif action == "down" then
    return { x = pos.x, y = pos.y - 1, z = pos.z }
  end
  local v = VEC[pos.f]
  return { x = pos.x + v.x, y = pos.y, z = pos.z + v.z }
end

local function sameCell(a, b)
  return a and b and a.x == b.x and a.y == b.y and a.z == b.z
end

local function atGoal(pos, goal)
  return pos.x == goal.x and pos.y == goal.y and pos.z == goal.z and (goal.f == nil or pos.f == goal.f)
end

local function validGoal(goal)
  return type(goal) == "table" and isInt(goal.x) and isInt(goal.y) and isInt(goal.z)
    and (goal.f == nil or (isInt(goal.f) and goal.f >= 0 and goal.f <= 3))
end

local function inspectBlock(t, fnName)
  local fn = t[fnName]
  if type(fn) ~= "function" then
    return nil
  end
  local ok, info = fn()
  if ok and type(info) == "table" and type(info.name) == "string" then
    return info
  end
  return nil
end

local function outOfFuel(t)
  if type(t.getFuelLevel) ~= "function" then
    return false
  end
  local fuel = t.getFuelLevel()
  return type(fuel) == "number" and fuel <= 0
end

-- ctx = { pose, map, turtle, cfg, now, sleep, report, abort, yield }
-- opts = { allowDig = false, allowAttack = false, reserve = nil }. reserve: fuel to keep
-- beyond the path; after a detour, a replanned path that leaves less fails low_fuel (the
-- caller can still divert), so many detours never run the tank dry.
-- Returns true, or false, { reason, pos, block, tried }. reason is "no_route",
-- "unknown_pose", "aborted" or "low_fuel"; also "no_fuel", "save_failed" or "turn_failed"
-- when the turtle cannot move, journal or turn at all (not routing problems, so never
-- retried). Before no_route, every blocked cell next to the turtle is looked at once more.
function M.travelTo(ctx, goal, opts)
  if not validGoal(goal) then
    error("route_travel.travelTo: goal needs integer x, y, z and optional facing 0..3", 2)
  end
  opts = opts or {}
  local cfg = settings(ctx.cfg)
  local pose, map, t = ctx.pose, ctx.map, ctx.turtle
  local report = ctx.report or function() end
  local wait = ctx.sleep or sleep
  local now = ctx.now or function()
    return os.epoch("utc") / 1000
  end

  local tried = {}
  local lastBlock = nil
  local replans = 0
  local disrupted = false
  local probed = false

  local function emit(action, block)
    local e = { kind = "blocked", pos = pose:get(), block = block, action = action }
    tried[#tried + 1] = copy(e)
    report(e)
  end

  local function fail(reason, block, need, fuel)
    return false, { reason = reason, pos = pose:get(), block = block, tried = tried, need = need, fuel = fuel }
  end

  -- Maps a pose-level failure (not an obstruction) to a final result, or nil if it is
  -- an ordinary obstruction.
  local function poseFailure(reason)
    if not pose:known() or POSE_LOST[reason] then
      return "unknown_pose"
    end
    if reason == "save_failed" then
      return "save_failed"
    end
    return nil
  end

  -- An entity, a turtle or an unidentified cause blocks only for entityBlockedTtl.
  local function transient(name)
    return name == "unknown" or name:sub(1, #TURTLE_PREFIX) == TURTLE_PREFIX
  end

  local function markBlocked(cell, name)
    map:markBlocked(cell.x, cell.y, cell.z, name, now(), transient(name) and cfg.entityBlockedTtl or nil)
    lastBlock = name
    return "replan"
  end

  -- Handles a failed move. Returns "moved", "replan", or "fatal", reason, block.
  local function handleBlocked(action, reason)
    local fatal = poseFailure(reason)
    if fatal then
      return "fatal", fatal
    end
    if outOfFuel(t) then
      return "fatal", "no_fuel"
    end
    local pos = pose:get()
    local cell = targetCell(pos, action)
    local d = DIRS[action]

    local function retry()
      local ok, why = pose[action](pose)
      if ok then
        return "moved"
      end
      local f = poseFailure(why)
      if f then
        return "fatal", f
      end
      if outOfFuel(t) then
        return "fatal", "no_fuel"
      end
      return nil
    end

    local info = inspectBlock(t, d.inspect)
    if not info then
      -- Nothing visible: a mob, player or dropped item. The turtle cannot tell which.
      for _ = 1, cfg.entityRetries do
        if opts.allowAttack then
          emit("attack", nil)
          t[d.attack]()
        end
        emit("wait_entity", nil)
        wait(cfg.entityWait)
        local r, f = retry()
        if r then
          return r, f
        end
        info = inspectBlock(t, d.inspect)
        if info then
          break
        end
      end
      if not info then
        return markBlocked(cell, "unknown")
      end
    end

    if info.name:sub(1, #TURTLE_PREFIX) == TURTLE_PREFIX then
      -- Another turtle is probably passing: wait longer before treating it as a wall.
      for _ = 1, cfg.turtleRetries do
        emit("wait_turtle", info.name)
        wait(cfg.turtleWait)
        local r, f = retry()
        if r then
          return r, f
        end
        info = inspectBlock(t, d.inspect)
        if not info or info.name:sub(1, #TURTLE_PREFIX) ~= TURTLE_PREFIX then
          break
        end
      end
      return markBlocked(cell, info and info.name or "unknown")
    end

    emit("wait_block", info.name)
    wait(cfg.blockWait)
    info = inspectBlock(t, d.inspect)
    if not info then
      local r, f = retry()
      if r then
        return r, f
      end
      info = inspectBlock(t, d.inspect)
    end
    return markBlocked(cell, info and info.name or "unknown")
  end

  -- Digs the cell the next action enters. The caller has walked the dig plan up to it,
  -- so the turtle faces it. Returns "cleared", "moved_off" (the turtle is not where the
  -- plan expected: nothing dug, replan), or false, block.
  local function digAhead(action, expected)
    local pos = pose:get()
    if not pos then
      return false, lastBlock
    end
    local cell = targetCell(pos, action)
    if not sameCell(cell, expected) then
      return "moved_off"
    end
    local d = DIRS[action]
    -- Re-inspect right before digging: protection is judged on what is there now.
    local info = inspectBlock(t, d.inspect)
    if info then
      if M.isProtected(info, cfg) then
        lastBlock = info.name
        map:markBlocked(cell.x, cell.y, cell.z, info.name, now())
        return false, info.name
      end
      emit("dig", info.name)
      if not t[d.dig]() then
        -- No tool or an unbreakable block: no route through it.
        return false, info.name
      end
    end
    -- Clear now (dug, or the block left); a refill or entity is handled by the next move.
    map:markPassable(cell.x, cell.y, cell.z)
    return "cleared"
  end

  -- Blocked cells a dig plan may cross: named, not "unknown", not protected by name.
  -- Tags are not stored in the map; digAhead re-checks them on the live block.
  local function diggable(_, _, _, cell)
    return type(cell.name) == "string" and cell.name ~= "unknown"
      and not M.isProtected({ name = cell.name }, cfg)
  end

  -- Returns route, or nil, "no_path" | "node_limit". A node_limit anywhere is final for
  -- this round: the search did not prove there is no detour, so nothing is dug.
  local function plan(pos)
    local base = { now = now(), yield = ctx.yield, nodeLimit = cfg.nodeLimit }
    local result, why = route_path.find(map, pos, goal, base)
    if result then
      return result
    end
    local limited = why == "node_limit"
    base.allowUnknown = true
    result, why = route_path.find(map, pos, goal, base)
    if result then
      return result
    end
    if limited or why == "node_limit" then
      return nil, "node_limit"
    end
    if not opts.allowDig then
      return nil, "no_path"
    end
    base.diggable = diggable
    base.digCost = cfg.digCost
    result, why = route_path.find(map, pos, goal, base)
    if result then
      result.dig = true
    end
    return result, why
  end

  -- Looks once more at every blocked cell next to the turtle (turning toward the sides it
  -- does not face; turns cost no fuel): a cell that is clear now is marked passable, one
  -- still occupied is marked again with what is there. True when a cell was cleared.
  local function reprobe(pos)
    local stamp, cleared = now(), false
    local function look(cell, fnName)
      local info = inspectBlock(t, fnName)
      if info then
        markBlocked(cell, info.name)
      else
        map:markPassable(cell.x, cell.y, cell.z)
        cleared = true
      end
    end
    for _, action in ipairs({ "up", "down" }) do
      local cell = targetCell(pos, action)
      if map:isBlocked(cell.x, cell.y, cell.z, stamp) then
        look(cell, DIRS[action].inspect)
      end
    end
    for k = 0, 3 do
      local f = (pos.f + k) % 4
      local v = VEC[f]
      local cell = { x = pos.x + v.x, y = pos.y, z = pos.z + v.z }
      if map:isBlocked(cell.x, cell.y, cell.z, stamp) then
        local cur = pose:get()
        while cur and cur.f ~= f do
          local op = (f - cur.f) % 4 == 3 and "turnLeft" or "turnRight"
          if not pose[op](pose) then
            return cleared
          end
          cur = pose:get()
        end
        if not cur then
          return cleared
        end
        look(cell, DIRS.forward.inspect)
      end
    end
    return cleared
  end

  local function fuelLeft()
    if type(t.getFuelLevel) ~= "function" then
      return nil
    end
    local fuel = t.getFuelLevel()
    return type(fuel) == "number" and fuel or nil
  end

  -- Index and cell of the first move in actions that enters a currently blocked cell.
  local function firstDig(pos, actions)
    local p = { x = pos.x, y = pos.y, z = pos.z, f = pos.f }
    local stamp = now()
    for i, action in ipairs(actions) do
      if action == "turnLeft" then
        p.f = (p.f + 3) % 4
      elseif action == "turnRight" then
        p.f = (p.f + 1) % 4
      else
        local c = targetCell(p, action)
        if map:isBlocked(c.x, c.y, c.z, stamp) then
          return i, c
        end
        p.x, p.y, p.z = c.x, c.y, c.z
      end
    end
    return nil
  end

  -- Bounded: every round ends the call, or counts a replan (capped at maxReplans), or
  -- completes its plan so the next round returns at the goal. Rounds yield through the
  -- turtle API (every move, turn and dig waits for its response) and route_path's yield.
  for _ = 1, cfg.maxReplans + 3 do
    if type(ctx.abort) == "function" and ctx.abort() then
      return fail("aborted", lastBlock)
    end
    local pos = pose:get()
    if not pos then
      return fail("unknown_pose", lastBlock)
    end
    if atGoal(pos, goal) then
      return true
    end
    if disrupted then
      replans = replans + 1
      if replans > cfg.maxReplans then
        return fail("no_route", lastBlock)
      end
      emit("replan", lastBlock)
      disrupted = false
    end

    local route, why = plan(pos)
    if not route and why ~= "node_limit" and not probed then
      probed = true
      if reprobe(pos) then
        emit("reprobe", lastBlock)
        pos = pose:get()
        if not pos then
          return fail("unknown_pose", lastBlock)
        end
        route, why = plan(pos)
      end
      pos = pose:get() or pos
    end
    if not route then
      if why == "node_limit" then
        emit("node_limit", lastBlock)
      end
      return fail("no_route", lastBlock)
    end
    -- A dig plan is walked only up to its first dig; then the turtle digs and replans.
    local digAt, digCell
    if route.dig then
      digAt, digCell = firstDig(pos, route.actions)
    end
    if route.dig and not digAt then
      return fail("no_route", lastBlock)
    end
    local fuel = fuelLeft()
    if replans > 0 and opts.reserve and fuel and fuel < route.moves + opts.reserve then
      return fail("low_fuel", lastBlock, route.moves + opts.reserve, fuel)
    end
    for i, action in ipairs(route.actions) do
      if type(ctx.abort) == "function" and ctx.abort() then
        return fail("aborted", lastBlock)
      end
      if i == digAt then
        local cleared, block = digAhead(action, digCell)
        if not cleared then
          return fail("no_route", block)
        end
        disrupted = true
        break
      end
      local ok, reason = pose[action](pose)
      if not ok then
        if action == "turnLeft" or action == "turnRight" then
          return fail(poseFailure(reason) or "turn_failed", lastBlock)
        end
        local result, fatal = handleBlocked(action, reason)
        if result == "fatal" then
          return fail(fatal, lastBlock)
        end
        disrupted = true
        break
      end
    end
  end
  return fail("no_route", lastBlock)
end

return M
