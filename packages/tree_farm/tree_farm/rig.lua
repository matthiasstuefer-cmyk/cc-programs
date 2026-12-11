-- tree_farm.rig: the turtle rig the chop routines run on: journaled moves with the in-tree fuel rule, the
-- recorded path home, the move cap and safeDig. Spec: "Chop routines" (common rules), "Fuel", "Saved state".
--
-- Frame (home = 0,0,0). The pose is a turtle_lib.pose Pose: x = right, y = up, z = BACK, facing f = 0..3
-- clockwise from the start facing, f = 0 faces the tree (turtle_lib.util.VEC[0] = { x = 0, z = -1 }, so
-- `forward` at f = 0 lowers z). rig:cell() gives { f, r, y }: forward = -z, right = x, up = y.
-- Face and side names in this module are home-frame directions: 0 "front" (toward the tree), 1 "right",
-- 2 "back", 3 "left".
-- Mirror (plane = "left", size 2): the logical frame is the physical one reflected left-right. turnTo, facingOf
-- and cell() speak the logical frame (the plane lies to the logical right); everything stored in state.chop.path
-- and every face(f) call stays physical. This is the only place that mirrors.
--
-- Saved in state.chop (the caller owns state and saveState; the pose saves itself):
--   path = list of { op, f }: one entry per move away from home (the op and the facing it was made at; up and
--          down need no facing); popped when the exact reverse move is made. Turns are not in the path.
--   moves = committed moves in this chop (away and homeward); the cap refuses only moves away from home,
--          so the way home stays open at the cap.
--   tripMoves = moves made while chop.trip is set (set by the routine around an inventory-full delivery trip);
--          they count in `moves` but not toward the cap: the cap tests moves - tripMoves. Fuel is unaffected.
--   pendingStep = { op, f, away, from } written before a move and cleared after its bookkeeping; after a
--          reboot rig:reconcile() decides from the recovered pose whether that move happened.
-- chop.trip is also set by tree_farm.recovery.resume whenever a chop is mid-way after a reboot: the walk home and the
-- climb back are then exempt from the cap like a delivery trip (bounded by the recorded path and the leaf caps, so
-- no runaway: only the cap's per-chop count is relaxed, fuel and the fuel rule are not).
-- Fuel rule: ensureFuel may burn several species logs, one at a time, until the requirement is met.
-- state.logFuel holds the measured fuel value of one log (inventory.refuel).
local corePose = require("turtle_lib.pose")
local util = require("turtle_lib.util")
local inventory = require("tree_farm.inventory")
local status = require("tree_farm.status")

local M = {}

local MAX_DIG_TRIES = 3 -- goHome: digs and retries per step (a leaf may regrow once or twice, never forever)
local SLACK = 2 -- spec "Fuel": the in-tree rule asks for the path home plus 2
local LEAF_NAME = "^[%w_.-]+:[%w_]*leaves$"

local SIDES = { front = 0, right = 1, back = 2, left = 3 }
local INSPECT = { front = "inspect", up = "inspectUp", down = "inspectDown" }
local MOVE_DIR = { forward = "front", up = "up", down = "down" }
local DIG = { front = "dig", up = "digUp", down = "digDown" }

local Rig = {}
Rig.__index = Rig
M.Rig = Rig

local function delta(op, f)
  local n = corePose.nextPose({ x = 0, y = 0, z = 0, f = f or 0 }, op)
  return n.x, n.y, n.z
end

local function isReverse(a, b)
  local ax, ay, az = delta(a.op, a.f)
  local bx, by, bz = delta(b.op, b.f)
  return ax == -bx and ay == -by and az == -bz
end

-- opts: turtle, pose (a turtle_lib Pose), cfg, record (species record), size, state (table, mutated),
-- saveState (function, called after every committed move), peripheral (the CC peripheral API, default the
-- global; the collector top-up reads the chest behind through it).
function M.new(opts)
  if type(opts) ~= "table" or type(opts.turtle) ~= "table" or type(opts.pose) ~= "table"
    or type(opts.record) ~= "table" or type(opts.state) ~= "table" then
    return nil, "rig needs turtle, pose, record and state"
  end
  local self = setmetatable({
    turtle = opts.turtle,
    pose = opts.pose,
    cfg = opts.cfg or {},
    record = opts.record,
    size = opts.size or opts.record.size,
    state = opts.state,
    saveState = opts.saveState or function() end,
    peripheral = opts.peripheral or peripheral,
  }, Rig)
  self.mirror = self.size == 2 and self.cfg.plane == "left"
  local chop = self.state.chop
  if chop ~= nil and type(chop) ~= "table" then
    return nil, "bad_path"
  end
  if chop and chop.path ~= nil then
    if type(chop.path) ~= "table" then
      return nil, "bad_path"
    end
    for i = 1, #chop.path do
      local e = chop.path[i]
      local moveOp = type(e) == "table" and corePose.MOVES[e.op]
      local flat = type(e) == "table" and (e.op == "up" or e.op == "down")
      if not moveOp or (not flat and not corePose.validFacing(e.f)) then
        return nil, "bad_path"
      end
    end
  end
  if not chop then
    chop = {}
    self.state.chop = chop
  end
  chop.path = chop.path or {}
  chop.moves = chop.moves or 0
  return self
end

function Rig:chop()
  return self.state.chop
end

function Rig:cell()
  local p = self.pose:get()
  if not p then
    return nil
  end
  local r = p.x
  if self.mirror and r ~= 0 then
    r = -r
  end
  return { f = -p.z, r = r, y = p.y }
end

function Rig:pathHome()
  return #self.state.chop.path
end

function Rig:cap()
  return self.record.worstMoves(self.size)
end

-- Block classification ------------------------------------------------------------------------

function Rig:isLog(info)
  if type(info) ~= "table" or not self.record.logs[info.name] then
    return false
  end
  if info.tags == nil then
    return true -- no tag data: the species name set decides
  end
  return info.tags["minecraft:logs"] == true
end

function Rig:isLeaf(info)
  if type(info) ~= "table" or type(info.name) ~= "string" then
    return false
  end
  if info.tags == nil then
    return info.name:match(LEAF_NAME) ~= nil
  end
  return info.tags["minecraft:leaves"] == true
end

-- A block with the tag minecraft:replaceable (short grass, a snow layer, ...): inspect and detect report it, but a
-- turtle moves through it and places into it, replacing it (seen in game, see docs/tree-farm.md). Without tag data
-- nothing counts as replaceable: the unknown block stops the turtle as before.
function Rig:isReplaceable(info)
  return type(info) == "table" and type(info.tags) == "table" and info.tags["minecraft:replaceable"] == true
end

-- A cell a sapling can be placed into without anything standing in it: empty or holding a replaceable block, but
-- never lava (a turtle that steps into it must not, and nothing is "not there" about lava).
function Rig:isEmptySpot(info)
  return self:isReplaceable(info) and not M.isLava(info)
end

function M.isLava(info)
  return type(info) == "table" and (info.name == "minecraft:lava"
    or (type(info.tags) == "table" and info.tags["minecraft:lava"] == true))
end

function Rig:lavaAhead(dir)
  local found, info = self.turtle[INSPECT[dir]]()
  return found and M.isLava(info)
end

-- The reason the turtle gives for a dig with no tool equipped.
function M.isNoTool(reason)
  return type(reason) == "string" and reason:find("No tool to dig with", 1, true) ~= nil
end

-- Every dig goes through this evidence check, including picking up a sapling.
function Rig:dig(dir)
  local ok, why = self.turtle[DIG[dir]]()
  self.digError = not ok and (M.isNoTool(why) and "no_tool" or "dig_failed") or nil
  if ok and status.notice(self.state, "no_tool", nil) then
    self.saveState()
  end
  return ok
end

-- Inspects dir ("front" | "up" | "down") and digs only a species log or a leaf.
-- Returns "dug" | "air" | "blocked", name. "air" also covers a replaceable block (grass, snow): the cell can be
-- entered without digging. A failed dig sets self.digError to "no_tool" when the turtle has nothing to dig with
-- (the cycle turns that into its own status), else "dig_failed"; any call clears it first.
function Rig:safeDig(dir)
  local inspect = INSPECT[dir]
  if not inspect then
    error("rig: bad direction " .. tostring(dir), 2)
  end
  self.digError = nil
  local found, info = self.turtle[inspect]()
  if not found then
    return "air"
  end
  local name = type(info) == "table" and info.name or nil
  if self:isEmptySpot(info) then
    return "air", name
  end
  if M.isLava(info) or not (self:isLog(info) or self:isLeaf(info)) then
    return "blocked", name
  end
  if self:dig(dir) then
    return "dug", name
  end
  return "blocked", name
end

-- true when the turtle has no tool to dig with, false when it has one, nil when this cannot be told now (not at
-- home, or a block above). Digs the empty cell above home (nothing there, so nothing is dug): a turtle without a
-- tool answers `false, "No tool to dig with"` to every dig, also of an empty cell (seen in game on the probe server,
-- 2026-12-10), one with a tool says there is nothing to dig. Only at home, and only when the cell above is empty
-- (inspectUp), so the probe can never remove a block.
function Rig:toolMissing()
  local c = self:cell()
  if not (c and c.f == 0 and c.r == 0 and c.y == 0) or self.turtle.inspectUp() then
    return nil
  end
  self:dig("up")
  return self.digError == "no_tool"
end

-- Turning -------------------------------------------------------------------------------------

function Rig:face(f)
  return self.pose:face(f)
end

-- The physical facing of a logical side ("front" | "right" | "back" | "left"), nil for another name.
function Rig:facingOf(side)
  local f = SIDES[side]
  if f ~= nil and self.mirror and (f == 1 or f == 3) then
    f = 4 - f
  end
  return f
end

-- side: "front" | "right" | "back" | "left" (home-frame directions, see the header).
function Rig:turnTo(side)
  local f = self:facingOf(side)
  if f == nil then
    return false, "bad_side"
  end
  return self.pose:face(f)
end

-- At the home cell the recorded path is empty by definition: drops what a finished or interrupted routine left
-- (a routine that does not walk its path back move by move, like the plane's direct descent). Returns true
-- when the turtle is at home.
function Rig:settleHome()
  local c = self:cell()
  if not (c and c.f == 0 and c.r == 0 and c.y == 0) then
    return false
  end
  local chop = self.state.chop
  if #chop.path > 0 then
    chop.path = {}
    self.saveState()
  end
  return true
end

-- Fuel ----------------------------------------------------------------------------------------

-- Burns one species log at a time until fuel >= need. false when there is none left.
function Rig:ensureFuel(need)
  local turtle = self.turtle
  while true do
    local fuel = turtle.getFuelLevel()
    if fuel == "unlimited" or fuel >= need then
      return true
    end
    local after, logFuel = inventory.refuel(turtle, self.record, fuel + 1, self.state.logFuel)
    self.state.logFuel = logFuel
    if after <= fuel then
      return false
    end
  end
end

-- Moves -----------------------------------------------------------------------------------------

-- Bookkeeping of one committed move: path push or pop, move count, pendingStep cleared, saved.
function Rig:commitStep(away, op, f)
  local chop = self.state.chop
  if away then
    chop.path[#chop.path + 1] = (op == "up" or op == "down") and { op = op } or { op = op, f = f }
  else
    chop.path[#chop.path] = nil
  end
  chop.moves = chop.moves + 1
  if chop.trip then
    chop.tripMoves = (chop.tripMoves or 0) + 1
  end
  chop.pendingStep = nil
  self.saveState()
end

-- One turtle action through the pose journal. Moves obey the cap and the fuel rule when they lead away from
-- home; the reverse of the last recorded move is always allowed. Returns true | false, reason.
function Rig:step(op)
  if corePose.TURNS[op] then
    return self.pose[op](self.pose)
  end
  if not corePose.MOVES[op] then
    return false, "bad_op"
  end
  local from = self.pose:get()
  if not from then
    return false, "unknown_pose"
  end
  -- Even a previously cleared route can contain lava when we come back.
  local dir = MOVE_DIR[op]
  if op == "back" then
    local ok, why = self:face((from.f + 2) % 4)
    if not ok then
      return false, why
    end
    local lava = self:lavaAhead("front")
    ok, why = self:face(from.f)
    if not ok then
      return false, why
    end
    if lava then
      return false, "blocked"
    end
  elseif self:lavaAhead(dir) then
    return false, "blocked"
  end
  local chop = self.state.chop
  -- Nothing is recorded while the pose journal or an earlier step still awaits recovery: the pose would
  -- refuse the move and the new record would replace (or invent) a step.
  if chop.pendingStep or (self.pose.data and self.pose.data.pending) then
    return false, "pending_recovery"
  end
  local top = chop.path[#chop.path]
  local away = not (top and isReverse({ op = op, f = from.f }, top))
  if away then
    if chop.moves - (chop.tripMoves or 0) + 1 > self:cap() then
      return false, "cap_reached"
    end
    if not self:ensureFuel(#chop.path + 1 + SLACK) then
      return false, "low_fuel"
    end
  end
  chop.pendingStep = { op = op, f = from.f, away = away, from = from }
  self.saveState()
  local ok, reason = self.pose[op](self.pose)
  if not ok then
    -- A pose that still awaits recovery may have moved (a failed commit save): keep the step for reconcile().
    if not (self.pose.data and self.pose.data.pending) then
      chop.pendingStep = nil
      self.saveState()
    end
    return false, reason
  end
  self:commitStep(away, op, from.f)
  return true
end

-- After a reboot and pose:recover(): settles a pendingStep from the recovered pose. A pose that moved on
-- from `from` means the step happened. Returns true when a pending step was settled; false when there was
-- none; false, "pending_recovery" while the pose journal is unsettled (call pose:recover() first) and
-- false, "unknown_pose" when the pose is lost: both keep pendingStep for the caller to resolve.
function Rig:reconcile()
  local chop = self.state.chop
  local pending = chop.pendingStep
  if not pending then
    return false
  end
  if self.pose.data and self.pose.data.pending then
    return false, "pending_recovery"
  end
  local now = self.pose:get()
  if not now then
    return false, "unknown_pose"
  end
  if not util.samePose(now, pending.from) then
    self:commitStep(pending.away, pending.op, pending.f)
  else
    chop.pendingStep = nil
    self.saveState()
  end
  return true
end

-- Walks the recorded path back until only `keep` entries are left (0 = home). A step blocked by a leaf or a
-- species log is dug and retried (bounded); anything else returns false, "blocked" and nothing is dug.
-- Returns true | false, reason.
function Rig:unwind(keep)
  local path = self.state.chop.path
  while #path > keep do
    local e = path[#path]
    local op, dir = "forward", "front"
    if e.op == "up" then
      op, dir = "down", "down"
    elseif e.op == "down" then
      op, dir = "up", "up"
    else
      local ok, why = self:face(e.op == "forward" and (e.f + 2) % 4 or e.f)
      if not ok then
        return false, why
      end
    end
    local moved, reason = false, nil
    for _ = 1, MAX_DIG_TRIES do
      moved, reason = self:step(op)
      if moved then
        break
      end
      if reason == "unknown_pose" or reason == "pending_recovery" or reason == "save_failed" then
        return false, reason
      end
      local result = self:safeDig(dir)
      if result == "blocked" then
        return false, "blocked"
      end
    end
    if not moved then
      return false, reason
    end
  end
  return true
end

-- Walks the whole recorded path back to home (see unwind).
function Rig:goHome()
  return self:unwind(0)
end

return M
