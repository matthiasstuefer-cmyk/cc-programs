-- tree_farm.recovery: what the program does at start-up when the turtle may have been interrupted, and the "Lost"
-- procedure. Spec: "Saved state and recovery" (steps 2 to 5), "Unverified".
--
-- resume(rig, state, env) -> "ok" | "lost"
--   1. rig.pose:recover(): the journal decides a pending move by the fuel level (a move costs exactly 1). A pending
--      turn cannot be decided (the tree_farm pose class has no turn evidence: a decision from remembered
--      surroundings was dropped, see the controller's ruling), and a move with unlimited fuel cannot either: the
--      pose becomes unknown.
--   2. rig:reconcile(): settles the rig's pendingStep from the recovered pose (the step happened or not).
--   3. The pose is known: "ok". The caller carries on with the saved phase; the chop routines continue from the
--      recorded path and their own intent fields.
--   4. The pose is unknown (reconcile said "unknown_pose", or the pose was unknown already): the Lost procedure.
--      "ok" when it found home and the facing, "lost" when it did not (the status says so, the pose stays unknown
--      and the turtle moves no more: cycle.step only polls while lost).
--
-- The Lost procedure moves the turtle on a throw-away pose of its own (a scout pose, kept in memory in a frame whose
-- origin is wherever the turtle stands), so the real pose file is never given a guess:
--   a. down until blocked, digging only species logs and leaves (rig:safeDig) at most record.maxH(size) + 3 times:
--      the ground, the delivery chest and anything else stop it. The turtle never probes in the air: no ground
--      found within that bound means "lost" at once.
--   b. bounded probing on that level, which is the home level (the ground is flat), nearest first: passes of
--      radius 1, 2, ... reach around where the descent ended (reach = state.chop.reach when a routine recorded one,
--      at most 6). Each pass is a depth-first walk limited to its square (a turtle cannot jump to a ring), one visit
--      per cell, free cells only (nothing is dug), backing out of each cell the way it came and ending at the
--      origin. A home next to the landing cell costs at most 9 moves (the 3x3 square); a pass costs at most 2 moves per cell, the
--      worst case (nothing found, reach 6) the sum over the six squares. Every step in keeps the fuel for the way
--      back to the origin and burns a held log only to pay for a step and its way back, so a low tank ends in "lost" (reason no_fuel) with the turtle at the
--      origin instead of stranded.
--   c. a cell is home when the delivery chest is below it (inventory.chestBelow) AND the facing can be told: at one
--      of the four facings the collector chest is behind (the tree is then in front), else exactly one facing shows
--      a species sapling or log in front. Both kinds of evidence must agree. A chest below with no such evidence is
--      some other chest and the walk goes on.
--   d. found: the turtle is turned to face the tree, the real pose is settled as home, facing 0, state.chop.path is
--      emptied (the routines re-enter from home as after any stop). rig.pendingStep and the pending pose entry are
--      not dropped silently: they go into state.notices.recovered_from_lost = { kind = "move" | "turn" | "pose", op }.
--      Species logs the descent had to dig (they are not on the cleared route: limbs) raise state.chop.limbsLeft,
--      because what hangs on them stays in the world (spec: "accepted and counted in limbsLeft").
--   5. Whenever the pose is known again ("ok") and a chop is mid-way, chop.trip is set: the walk home and the climb
--      back are not new work and do not count toward the move cap (the plane's cap 5h+3 would be exceeded by one
--      reboot inside a tall tree otherwise and the chop would halt on cap_reached).
--
-- The tree_farm Pose class (M.Pose, M.newPose) is the core turtle_lib pose with turnEvidence explicitly nil.
local corePose = require("turtle_lib.pose")
local util = require("turtle_lib.util")
local inventory = require("tree_farm.inventory")
local status = require("tree_farm.status")

local M = {}

M.MAX_REACH = 6 -- spec: the footprint of a chop, at most 6 cells
M.DESCENT_SLACK = 3 -- descent bound = species height + this

local Pose = setmetatable({}, { __index = corePose.Pose })
Pose.__index = Pose
M.Pose = Pose

-- A pending turn is undecidable here: nothing the program saved tells whether the turtle turned. The pose becomes
-- unknown and the Lost procedure finds the facing again from the landmarks.
function Pose:turnEvidence(pending) -- luacheck: ignore
  return nil
end

function M.newPose(path, deps, data)
  return corePose.new(path, deps, data, Pose)
end

-- Scout ---------------------------------------------------------------------------------------------------------

local function newScout(turtle)
  local scout = assert(corePose.new("scout", { turtle = turtle }, { v = 1, known = true, pose = { x = 0, y = 0, z = 0, f = 0 } }))
  scout.save = function() return true end -- in memory: a crash in the search leaves the real pose unknown
  return scout
end

-- A move needs fuel; burn a log of the species when the tank is empty. false when the turtle cannot move.
local function canMove(rig)
  local fuel = rig.turtle.getFuelLevel()
  return fuel == "unlimited" or fuel >= 1 or rig:ensureFuel(1)
end

local function inSet(list, name)
  for _, item in ipairs(list) do
    if item == name then
      return true
    end
  end
  return false
end

-- The tree is in front: a sapling of the species or one of its logs.
local function treeInFront(rig)
  local found, info = rig.turtle.inspect()
  if not found or type(info) ~= "table" then
    return false
  end
  return inSet(rig.record.saplings, info.name) or rig:isLog(info)
end

-- The collector chest behind. In charcoal mode a furnace stands beside the turtle at home level: with the turtle turned,
-- that furnace is "behind" too and has an inventory, so it must never count as the collector (it would make the
-- landmark ambiguous or point the search at the wrong facing).
local function collectorBehind(rig)
  if inventory.hasInventoryAt(rig.peripheral, "back") ~= true then
    return false
  end
  if rig.cfg and rig.cfg.deliver == "charcoal" and require("tree_farm.furnace").isFurnace(rig.peripheral, "back") then
    return false
  end
  return true
end

-- At the scout's cell: is this home? Leaves the turtle facing the tree when it is (true), and facing where it
-- started otherwise (false).
local function isHome(rig, scout)
  if not inventory.chestBelow(rig.turtle, rig.peripheral) then
    return false
  end
  local start = scout:get().f
  local collector, tree = {}, {}
  for i = 0, 3 do
    local f = (start + i) % 4
    scout:face(f)
    if collectorBehind(rig) then
      collector[#collector + 1] = f
    end
    if treeInFront(rig) then
      tree[#tree + 1] = f
    end
  end
  local face
  if #collector == 1 and (#tree == 0 or (#tree == 1 and tree[1] == collector[1])) then
    face = collector[1]
  elseif #collector == 0 and #tree == 1 then
    face = tree[1]
  end
  scout:face(face or start)
  return face ~= nil
end

local function key(x, z)
  return x * 1000 + z
end

-- One depth-first pass over the level, limited to the square of `radius` around the origin of the scout frame.
-- Nearest cells are not skipped by an outer pass; the caller runs radius 1, 2, ... so the nearest cells are
-- probed first. Every move keeps enough fuel for the way back to the origin (depth + 1 before a step in), so a
-- low tank never strands the turtle: the pass simply does not go deeper. Returns true (home found, turtle facing
-- the tree) or false, "not_found" | "stuck"; the turtle is back at the origin after any false.
local function walkPass(rig, scout, radius, stats)
  local visited = { [key(0, 0)] = true }
  local frames = { { tried = 0 } }
  while #frames > 0 do
    local frame = frames[#frames]
    if frame.tried < 4 then
      local dir = frame.tried
      frame.tried = frame.tried + 1
      local p = scout:get()
      local v = util.VEC[dir]
      local nx, nz = p.x + v.x, p.z + v.z
      if not visited[key(nx, nz)] and math.abs(nx) <= radius and math.abs(nz) <= radius then
        visited[key(nx, nz)] = true
        if rig:ensureFuel(#frames + 1) then -- the step in and the way back; burns a held log only when short
          scout:face(dir)
          if not rig:lavaAhead("front") and scout:forward() then
            stats.moves = stats.moves + 1
            if isHome(rig, scout) then
              return true
            end
            frames[#frames + 1] = { tried = 0, came = dir }
          end
        end
      end
    else
      table.remove(frames)
      if #frames > 0 then
        scout:face((frame.came + 2) % 4)
        if rig:lavaAhead("front") or not scout:forward() then
          return false, "stuck"
        end
        stats.moves = stats.moves + 1
      end
    end
  end
  return false, "not_found"
end

-- Returns true (home found, turtle facing the tree) or false, reason. stats.logs counts the species logs the descent
-- had to dig: they are not on the routine's cleared route, so they were limbs (branch roots); stats.moves counts
-- the probing moves.
local function search(rig, state, stats)
  local record, size = rig.record, rig.size
  local scout = newScout(rig.turtle)
  local reach = state.chop and state.chop.reach
  if type(reach) ~= "number" or reach < 1 or reach % 1 ~= 0 then
    reach = M.MAX_REACH
  end
  reach = math.min(reach, M.MAX_REACH)

  -- a. down until blocked; a block below needs no fuel, only a real move does
  local limit = record.maxH(size) + M.DESCENT_SLACK
  local grounded = false
  for _ = 1, 2 * limit + 2 do
    -- safeDig: "air" is nothing below or a replaceable block (grass, a snow layer): the turtle moves down into it;
    -- "blocked" is the ground (a flower, the delivery chest, anything that stops a turtle)
    local result, name = rig:safeDig("down")
    if result == "dug" then
      if rig.record.logs[name] then
        stats.logs = stats.logs + 1
      end
    elseif result == "blocked" then
      if rig.digError == "no_tool" then
        return false, "no_tool" -- a log or leaf in the way and nothing to cut it with: not ground
      end
      grounded = true
      break
    else
      if not canMove(rig) then
        return false, "no_fuel"
      end
      if not scout:down() then
        break
      end
      limit = limit - 1
      if limit <= 0 then
        break
      end
    end
  end
  if not grounded then
    return false, "no_ground"
  end

  -- b. nearest first: passes of radius 1, 2, ... reach
  if isHome(rig, scout) then
    return true
  end
  local why = "not_found"
  for radius = 1, reach do
    local found, reason = walkPass(rig, scout, radius, stats)
    if found then
      return true
    end
    why = reason
    if reason == "stuck" then
      break
    end
  end
  local fuel = rig.turtle.getFuelLevel()
  if why == "not_found" and fuel ~= "unlimited" and fuel < 2 then
    why = "no_fuel"
  end
  return false, why
end

-- Lost procedure ------------------------------------------------------------------------------------------------

local function lostProcedure(rig, state, env, pending)
  local save = env.saveState or rig.saveState
  status.set(state, "lost", { reason = "searching" })
  save()
  if env.redraw then
    env.redraw()
  end
  local stats = { logs = 0, moves = 0 }
  local found, why = search(rig, state, stats)
  if stats.logs > 0 then
    -- logs cut on the way down may have joined a branch to the trunk: what hangs on them stays in the world
    -- (spec: "accepted and counted in limbsLeft"); the routines add to this count, so it is kept in the chop
    state.chop.limbsLeft = (state.chop.limbsLeft or 0) + stats.logs
  end
  if not found then
    if why == "no_tool" then
      status.notice(state, "no_tool", {}) -- the cause outlives the "lost" line the cycle writes every poll
    end
    status.set(state, "lost", { reason = why })
    save()
    if env.redraw then
      env.redraw()
    end
    return "lost"
  end
  rig.pose:settle({ x = 0, y = 0, z = 0, f = 0 }, "ok", "lost_home")
  local chop = state.chop
  local step = chop.pendingStep
  local kind, op = "pose", nil
  if pending then
    kind = corePose.TURNS[pending.op] and "turn" or "move"
    op = pending.op
  elseif step then
    kind, op = "move", step.op
  end
  chop.pendingStep = nil
  chop.path = {}
  status.notice(state, "recovered_from_lost", { kind = kind, op = op })
  if state.status and state.status.code == "lost" then
    state.status = nil
  end
  save()
  return "ok"
end

function M.resume(rig, state, env)
  local pose = rig.pose
  local pending = pose.data and pose.data.pending and util.copy(pose.data.pending) or nil
  pose:recover()
  local _, why = rig:reconcile()
  if why == "pending_recovery" then
    pose:giveUp("pending_recovery")
  end
  local result = "ok"
  if not pose:known() then
    result = lostProcedure(rig, state, env, pending)
  end
  if result == "ok" then
    local chop = state.chop
    local dirty = false
    if chop.mode ~= nil and chop.mode ~= "done" and not chop.trip then
      -- the walk home and the climb back after a reboot are not new work: like a delivery trip they do not count
      -- toward the cap (a tall tree with a reboot in the middle would otherwise reach it and halt)
      chop.trip = true
      dirty = true
    end
    if state.status and state.status.code == "lost" then
      state.status = nil
      dirty = true
    end
    if dirty then
      local save = env.saveState or rig.saveState
      save()
    end
  end
  return result
end

return M
