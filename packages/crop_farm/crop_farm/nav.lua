-- crop_farm.nav: guarded travel on the compiled route. Every forward, up and down is checked just
-- before it runs: the cell ahead must read as proven clear air, and the fuel must cover the move
-- and the way home. Each step is announced as a leg in the journal first, journaled through
-- turtle_lib.pose, and the cursor advances only when the committed pose is the step's end.
-- Results: { kind, code?, detail? } as in the plan; a blocked step keeps its leg and is retried.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local profiles = require("crop_farm.profiles")
local routeMod = require("crop_farm.route")
local journal = require("crop_farm.journal")

local isInt, samePose, copy = util.isInt, util.samePose, util.copy

local M = {}

local MOVES = { forward = true, up = true, down = true }
local INSPECT = { forward = "inspect", up = "inspectUp", down = "inspectDown" }

local Nav = {}
Nav.__index = Nav

local function result(kind, code, detail) return { kind = kind, code = code, detail = detail } end

local function failOf(reason)
  if reason == "save_failed" or reason == "latched" then return result("error", "save_failed") end
  return result("error", "bad_state", { why = reason })
end

local function sameStep(a, b)
  return a.op == b.op and a.cell == b.cell and samePose(a.from, b.from) and samePose(a.to, b.to)
end

-- opts = { journal, route, config, deps, isAir, noClearAir? }. isAir(found, detail) is the entry's verified
-- classifier of an inspection result. nil, why for anything missing.
function M.new(opts)
  if type(opts) ~= "table" then return nil, "nav: options required" end
  local j, deps = opts.journal, opts.deps
  if type(j) ~= "table" or type(j.pose) ~= "table" or type(j.route) ~= "table" then return nil, "nav: needs a journal" end
  if type(opts.route) ~= "table" or opts.route.fingerprint ~= j.route.fingerprint then
    return nil, "nav: the route does not match the journal"
  end
  local config = opts.config
  if type(config) ~= "table" or type(config.dock) ~= "table" or not profiles.safeInt(config.fuelMargin)
    or config.fuelMargin < 0 then
    return nil, "nav: needs the validated config"
  end
  local turtle = type(deps) == "table" and deps.turtle
  if type(turtle) ~= "table" or type(turtle.getFuelLevel) ~= "function" or type(turtle.inspect) ~= "function"
    or type(turtle.inspectUp) ~= "function" or type(turtle.inspectDown) ~= "function" then
    return nil, "nav: needs deps.turtle with fuel and inspect"
  end
  -- Without clear-air evidence (opts.noClearAir) the nav never moves: turns, the marker check and the local
  -- pose confirmation still work, a move is refused with dock_unqualified.
  if type(opts.isAir) ~= "function" and opts.noClearAir ~= true then return nil, "nav: needs the verified air classifier" end
  return setmetatable({ j = j, route = j.route, config = config, turtle = turtle, isAir = opts.isAir }, Nav)
end

-- False without clear-air evidence: nothing may be unloaded, burned or saved for a walk it cannot take.
function Nav:canTravel() return self.isAir ~= nil end

-- A known, settled turtle resting on the dock cell.
function Nav:atHome()
  local d = self.j.data
  return d.known and not d.pending and d.cell == 1 and d.pose.x == 0 and d.pose.y == 0 and d.pose.z == 0
end

-- True only with a settled pose at the dock cell whose marker check is still valid.
function Nav:atDock()
  return not self.j.latched and self:atHome() and self.j.data.dockVerified == true
end

-- nil when the fuel allows the move; else a result that holds the turtle. Unlimited fuel skips it.
function Nav:fuelGate(step, outbound)
  local fuel = self.turtle.getFuelLevel()
  if fuel == "unlimited" then return nil end
  if not isInt(fuel) or fuel < 0 then return result("error", "bad_state", { why = "fuel" }) end
  local d = self.j.data
  local need
  if outbound then
    need = 1 + routeMod.returnMoves(self.route, step.cell, step.to.y < routeMod.CRUISE_Y) + self.config.fuelMargin
  else
    need = routeMod.returnMoves(self.route, d.cell, d.pose.y < routeMod.CRUISE_Y)
  end
  if fuel < need then return result("wait", "need_fuel", { have = fuel, need = need }) end
  return nil
end

-- Announces, guards and journals one step; advances the cursor if the pose got there.
function Nav:run(step, purpose, outbound)
  local j = self.j
  if j.latched then return result("error", "save_failed") end
  local d = j.data
  if not d.known then return result("error", "pose_unknown") end
  if d.pending then return result("error", "pending_recovery") end
  local clean = journal.legalStep(self.route, step)
  if not clean or not samePose(clean.from, d.pose) then return result("error", "bad_step") end
  local isMove = MOVES[clean.op]
  -- The direction is the step's own: away from home (or deeper) or back toward it.
  local away = clean.op == "down" or (clean.op == "forward" and clean.cell > d.cell)
  if isMove and away ~= outbound then return result("error", "bad_step", { why = "direction" }) end
  if isMove and self.isAir == nil then
    return result("error", "dock_unqualified", { what = "the clear-air reading" })
  end
  if isMove and clean.op == "forward" and d.cell == 1 and not d.dockVerified then
    return result("error", "dock_unverified")
  end
  -- The snapshot after the step must hold together before anything is issued.
  local leftDock = clean.op == "forward" and d.cell == 1
  local after = { pose = clean.to, cell = clean.cell, leg = false, dockVerified = d.dockVerified and not leftDock }
  local fits, fitWhy = j:accepts(after)
  if not fits then return result("error", "bad_state", { why = fitWhy }) end
  if isMove then
    local held = self:fuelGate(clean, outbound)
    if held then return held end
  end

  if not (d.leg and d.leg.purpose == purpose and sameStep(d.leg.step, clean)) then
    local ok, why = j:commit({ leg = { step = clean, purpose = purpose } })
    if not ok then return failOf(why) end
  end
  if isMove then
    local found, detail = self.turtle[INSPECT[clean.op]]()
    if not self.isAir(found, detail) then
      if found == true and type(detail) == "table" and type(detail.name) == "string" then
        return result("blocked", "route_blocked", { cause = "block", id = detail.name })
      end
      return result("blocked", "route_blocked", { cause = "unclear" })
    end
  end

  local ok, reason = j.pose:journal(clean.op)
  if not ok then
    if reason == "save_failed" then return result("error", "save_failed") end
    if reason == "pending_recovery" or reason == "unknown_pose" then return result("error", reason) end
    if reason == "Out of fuel" then return result("wait", "need_fuel", { have = 0 }) end
    return result("blocked", "route_blocked", { cause = "move_failed", reason = reason })
  end
  if not samePose(j.pose:get(), clean.to) then return result("error", "bad_state", { why = "pose" }) end
  local advanced, why = j:commit({ cell = clean.cell, leg = false, dockVerified = after.dockVerified })
  if not advanced then return failOf(why) end
  return result("ok", nil, { pose = copy(clean.to) })
end

-- One step of a route leg. outbound: the step goes away from home (fuel must also cover the way
-- back and the margin); otherwise it retreats and the fuel must cover the remaining return.
function Nav:step(step, outbound)
  if type(outbound) ~= "boolean" then return result("error", "bad_step") end
  local op = type(step) == "table" and step.op
  local purpose = (op == "up" or op == "down") and "visit" or (outbound and "outbound" or "returning")
  return self:run(step, purpose, outbound)
end

-- nil when the turtle is settled on the dock cell; else the result that says why not.
function Nav:ready()
  local d = self.j.data
  if self.j.latched then return result("error", "save_failed") end
  if not d.known then return result("error", "pose_unknown") end
  if d.pending then return result("error", "pending_recovery") end
  if not self:atHome() then return result("error", "not_at_dock") end
  return nil
end

-- Turns on the dock cell to the facing (0..3, dock frame).
function Nav:faceDock(facing)
  if not pose.validFacing(facing) then return result("error", "bad_step") end
  local blocked = self:ready()
  if blocked then return blocked end
  for _ = 1, 2 do
    local at = self.j.data.pose
    local diff = (facing - at.f) % 4
    if diff == 0 then break end
    local op = diff == 3 and "turnLeft" or "turnRight"
    local r = self:run({ op = op, from = copy(at), to = pose.nextPose(at, op), cell = 1 }, "dock", false)
    if r.kind ~= "ok" then return r end
  end
  return result("ok", nil, { pose = copy(self.j.data.pose) })
end

-- Looks at the marker on the left of the dock cell and returns to the saved facing. Verified
-- only when the marker is there; a failed turn leaves the dock unverified.
function Nav:verifyDock()
  local j = self.j
  local blocked = self:ready()
  if blocked then return blocked end
  local saved = j.data.pose.f
  -- Void the check first; it is restored only once the marker is seen and the facing is back.
  if j.data.dockVerified then
    local ok, why = j:commit({ dockVerified = false })
    if not ok then return failOf(why) end
  end
  local r = self:faceDock(journal.MARKER_FACING)
  if r.kind ~= "ok" then return r end
  local found, detail = self.turtle.inspect()
  local seen = found == true and type(detail) == "table" and detail.name == self.config.dock.markerId
  local name = found == true and type(detail) == "table" and type(detail.name) == "string" and detail.name or nil
  r = self:faceDock(saved)
  if r.kind ~= "ok" then return r end
  if not seen then return result("error", "dock_marker", { found = name }) end
  local ok, why = j:commit({ dockVerified = true })
  if not ok then return failOf(why) end
  return result("ok", "dock_verified")
end

return M
