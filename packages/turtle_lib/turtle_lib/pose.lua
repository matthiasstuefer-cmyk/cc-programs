-- turtle_lib.pose: journaled pose core with crash recovery. Every move or turn saves a pending
-- entry before the turtle acts and commits the new pose after it, so a restart can decide what
-- happened. A pending move is decided by the fuel level (a move costs 1 fuel, a failed one 0);
-- anything the core cannot decide is offered to hooks and otherwise ends as "unknown".
-- Subclasses can override onCommit, canUseMoveFuel, moveEvidence, turnEvidence and undecided.
local state = require("turtle_lib.state")
local util = require("turtle_lib.util")

local M = {}

local copy, isInt, VECTORS = util.copy, util.isInt, util.VEC

M.MOVES = { forward = true, back = true, up = true, down = true }
M.TURNS = { turnLeft = true, turnRight = true }

function M.validFacing(f)
  return isInt(f) and f >= 0 and f <= 3
end

function M.validPose(p)
  return type(p) == "table" and isInt(p.x) and isInt(p.y) and isInt(p.z) and M.validFacing(p.f)
end

-- Pose after op from pose p (pure).
function M.nextPose(p, op)
  local n = { x = p.x, y = p.y, z = p.z, f = p.f }
  if op == "forward" or op == "back" then
    local v = VECTORS[p.f]
    local sign = op == "back" and -1 or 1
    n.x = p.x + v.x * sign
    n.z = p.z + v.z * sign
  elseif op == "up" then
    n.y = p.y + 1
  elseif op == "down" then
    n.y = p.y - 1
  elseif op == "turnRight" then
    n.f = (p.f + 1) % 4
  elseif op == "turnLeft" then
    n.f = (p.f + 3) % 4
  end
  return n
end

-- Cleans loaded data: { v = version, known = bool, pose?, pending? }. A malformed pose or
-- pending entry cannot be trusted: the pose becomes unknown. Other fields are the caller's.
function M.sanitize(data, version)
  if type(data) ~= "table" then
    return nil, "pose data is not a table"
  end
  if version ~= nil and data.v ~= version then
    return nil, "unsupported pose version " .. tostring(data.v)
  end
  local out = { v = version, known = false }
  if data.known == true and M.validPose(data.pose) then
    local pending = data.pending
    if pending == nil then
      out.known = true
      out.pose = copy(data.pose)
    elseif type(pending) == "table" and (M.MOVES[pending.op] or M.TURNS[pending.op])
      and M.validPose(pending.from) then
      out.known = true
      out.pose = copy(data.pose)
      out.pending = copy(pending)
    end
  end
  return out
end

local Pose = {}
Pose.__index = Pose
M.Pose = Pose

-- data is already sanitized; class defaults to M.Pose (a subclass passes its own).
function M.new(path, deps, data, class)
  if type(deps) ~= "table" or type(deps.turtle) ~= "table" then
    return nil, "pose needs deps.turtle"
  end
  return setmetatable({ path = path, deps = deps, data = data }, class or Pose)
end

-- Hooks: defaults for a subclass without evidence beyond the fuel level.
function Pose:onCommit() end

function Pose:canUseMoveFuel(pending) -- luacheck: ignore
  return true
end

function Pose:moveEvidence(pending, from, to) -- luacheck: ignore
  return nil
end

function Pose:turnEvidence(pending) -- luacheck: ignore
  return nil
end

function Pose:undecided(kind, pending) -- luacheck: ignore
  return self:giveUp("none")
end

function Pose:save()
  return state.save(self.path, self.data)
end

local function savePose(self, known, newPose, pending)
  local data = self.data
  local oldKnown, oldPose, oldPending = data.known, data.pose, data.pending
  data.known, data.pose, data.pending = known, newPose, pending
  local called, saved = pcall(self.save, self)
  if not called or not saved then
    data.known, data.pose, data.pending = oldKnown, oldPose, oldPending
  end
  if not called then error(saved, 0) end
  return saved
end

function Pose:get()
  if not self.data.known then
    return nil
  end
  return copy(self.data.pose)
end

function Pose:known()
  return self.data.known == true
end

-- Saves pending, performs op, commits the new pose.
function Pose:journal(op)
  if not self.data.known then
    return false, "unknown_pose"
  end
  if self.data.pending then
    return false, "pending_recovery"
  end
  if not (M.MOVES[op] or M.TURNS[op]) then
    return false, "bad_op"
  end
  local t = self.deps.turtle
  local from = copy(self.data.pose)
  local pending = { op = op, from = from }
  if M.MOVES[op] then
    pending.fuelBefore = t.getFuelLevel()
  end
  if not savePose(self, true, self.data.pose, pending) then
    return false, "save_failed"
  end
  local ok, reason = t[op]()
  local nextPose = ok and M.nextPose(from, op) or self.data.pose
  if not savePose(self, true, nextPose, nil) then
    return false, "save_failed"
  end
  if not ok then
    return false, reason or (op .. "_failed")
  end
  self:onCommit()
  return true
end

function Pose:forward()
  return self:journal("forward")
end

function Pose:back()
  return self:journal("back")
end

function Pose:up()
  return self:journal("up")
end

function Pose:down()
  return self:journal("down")
end

function Pose:turnLeft()
  return self:journal("turnLeft")
end

function Pose:turnRight()
  return self:journal("turnRight")
end

function Pose:face(f)
  if not M.validFacing(f) then
    return false, "bad_facing"
  end
  if not self.data.known then
    return false, "unknown_pose"
  end
  -- An unsettled journal (the last turn or move may not be in the stored pose) cannot vouch for the facing.
  if self.data.pending then
    return false, "pending_recovery"
  end
  local diff = (f - self.data.pose.f) % 4
  local op, n = "turnRight", diff
  if diff == 3 then
    op, n = "turnLeft", 1
  end
  for _ = 1, n do
    local ok, reason = self:journal(op)
    if not ok then
      return false, reason
    end
  end
  return true
end

-- Saves a recovery verdict and clears pending. A verdict that cannot be saved is kept (with
-- the pending entry it decides), so the next recover() retries only its save: evidence is
-- not gathered again and the operator is not asked again.
local function commitVerdict(self, verdict)
  local saved = savePose(self, verdict.known, verdict.pose and copy(verdict.pose), nil)
  if not saved then
    verdict.pending = self.data.pending
    self.unsaved = verdict
  else
    self.unsaved = nil
    if verdict.known then self:onCommit() end
  end
  local detail = copy(verdict.detail)
  detail.saveFailed = not saved or nil
  return verdict.result, detail
end

-- Commits a decided pose and clears pending.
function Pose:settle(pose, result, source)
  return commitVerdict(self, { known = true, pose = copy(pose), result = result,
    detail = { pose = copy(pose), source = source } })
end

function Pose:giveUp(source)
  return commitVerdict(self, { known = false, result = "unknown", detail = { source = source } })
end

-- True while an operation awaits recovery (the stored pose may not be where the turtle is).
function Pose:hasPending()
  return self.data.pending ~= nil
end

function Pose:recoverMove(pending)
  local from = pending.from
  local to = M.nextPose(from, pending.op)

  if self:canUseMoveFuel(pending) then
    local fuel = self.deps.turtle.getFuelLevel()
    if type(fuel) == "number" and type(pending.fuelBefore) == "number" then
      if fuel == pending.fuelBefore - 1 then
        return self:settle(to, "moved", "fuel")
      elseif fuel == pending.fuelBefore then
        return self:settle(copy(from), "not_moved", "fuel")
      end
    end
  end

  local verdict, source = self:moveEvidence(pending, copy(from), copy(to))
  if verdict == "moved" then
    return self:settle(to, "moved", source or "evidence")
  elseif verdict == "not_moved" then
    return self:settle(copy(from), "not_moved", source or "evidence")
  end
  return self:undecided("move", pending)
end

function Pose:recoverTurn(pending)
  local result, detail = self:turnEvidence(pending)
  if result ~= nil then
    return result, detail
  end
  return self:undecided("turn", pending)
end

-- detect waits in the turtle's command queue. Earlier operations can still be queued
-- after termination, so drain before reading fuel or any other recovery evidence.
function Pose:drain()
  self.deps.turtle.detect()
end

-- Decides an interrupted operation. Returns "ok" | "moved" | "not_moved" | "turned" |
-- "not_turned" | "unknown", detail.
function Pose:recover()
  local pending = self.data.pending
  if not pending then
    if self.data.known then
      return "ok", { pose = copy(self.data.pose) }
    end
    return "unknown", {}
  end
  local unsaved = self.unsaved
  if unsaved and unsaved.pending == pending then
    return commitVerdict(self, unsaved)
  end
  self:drain()
  if M.MOVES[pending.op] then
    return self:recoverMove(pending)
  end
  return self:recoverTurn(pending)
end

return M
