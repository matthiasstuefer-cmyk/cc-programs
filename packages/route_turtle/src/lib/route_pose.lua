-- Journaled pose for the route turtle and GPS-free crash recovery.
-- The generic journal (pending saved before a move or turn, committed after; a pending move
-- decided by the fuel level) lives in turtle_lib.pose; this module adds the dock, the map
-- fingerprints, GPS and the "ask the operator" fallback. The turtle never acts on a pose it is
-- not sure of: anything undecidable ends as "unknown" until re-zeroed at the dock.
local core = require("turtle_lib.pose")
local state = require("turtle_lib.state")
local route_util = require("src.lib.route_util")

local M = {}
M.VERSION = 1
M.GPS_TIMEOUT = 2
M.COMPASS = { "north", "east", "south", "west" }

local COMPASS_INDEX = { north = 0, east = 1, south = 2, west = 3 }
local LANDMARK_DIRS = { down = true, front = true }

-- Subclass of the core journal: every method not defined here is the core's.
local Pose = setmetatable({}, { __index = core.Pose })
Pose.__index = Pose

local copy = route_util.copy
local isInt = route_util.isInt
local validFacing = core.validFacing

local function round(v)
  return math.floor(v + 0.5)
end

local function validCell(c)
  return type(c) == "table" and isInt(c.x) and isInt(c.y) and isInt(c.z)
end

-- Facing (dock-relative) of a compass word, given the compass the dock's forward faces.
function M.compassToFacing(dockCompass, compass)
  local d, c = COMPASS_INDEX[dockCompass], COMPASS_INDEX[compass]
  if not d or not c then
    return nil
  end
  return (c - d) % 4
end

function M.facingToCompass(dockCompass, f)
  local d = COMPASS_INDEX[dockCompass]
  if not d or not validFacing(f) then
    return nil
  end
  return M.COMPASS[((f + d) % 4) + 1]
end

-- World delta (Minecraft axes: north = -z, east = +x) to dock-relative axes.
-- World vector = dock vector rotated right d times; undo with d left rotations.
function M.worldToDock(dockCompass, dx, dy, dz)
  local d = COMPASS_INDEX[dockCompass]
  if not d then
    return nil
  end
  local x, z = dx, dz
  for _ = 1, d do
    x, z = z, -x
  end
  -- + 0 turns a negated zero (-0) into 0, so cell keys ("x,y,z") never read "-0".
  return { x = x + 0, y = dy, z = z + 0 }
end

-- Dock-relative cell { x, y, z } of a world (F3) cell, from the dock's recorded world
-- coordinates and compass; nil, "no_dock_world" when the dock has none. No GPS involved.
function M.worldToPose(dock, world)
  if type(dock) ~= "table" or not validCell(dock.world) then
    return nil, "no_dock_world"
  end
  if not validCell(world) then
    return nil, "bad_world"
  end
  return M.worldToDock(dock.compass, world.x - dock.world.x, world.y - dock.world.y, world.z - dock.world.z)
end
M.nextPose = core.nextPose

local function samePos(a, b)
  return a.x == b.x and a.y == b.y and a.z == b.z
end

-- Block name from an inspect result; "air" when nothing is there.
local function inspectName(fn)
  local ok, info = fn()
  if ok and type(info) == "table" and type(info.name) == "string" then
    return info.name
  end
  return "air"
end

function M.migrate(data)
  if type(data) ~= "table" then
    return nil, "route pose data is not a table"
  end
  if data.v ~= M.VERSION then
    return nil, "unsupported route pose version " .. tostring(data.v)
  end
  -- A malformed pose or pending entry cannot be trusted: the pose becomes unknown.
  local out = core.sanitize(data, M.VERSION)
  local dock = data.dock
  if type(dock) == "table" and COMPASS_INDEX[dock.compass] and type(dock.landmark) == "table"
    and LANDMARK_DIRS[dock.landmark.dir] and type(dock.landmark.name) == "string" then
    out.dock = copy(dock)
    if not validCell(dock.gpsOrigin) then
      out.dock.gpsOrigin = nil
    end
    if not validCell(dock.world) then
      out.dock.world = nil
    end
  end
  return out
end

-- Opens the pose journal at path. A missing file means "unknown pose", never "at the dock".
function M.open(path, deps)
  if type(deps) ~= "table" or type(deps.turtle) ~= "table" then
    return nil, "route_pose needs deps.turtle"
  end
  local data, err = M.migrate(state.load(path, { v = M.VERSION, known = false }))
  if not data then
    return nil, err
  end
  return core.new(path, deps, data, Pose)
end

function Pose:dock()
  return copy(self.data.dock)
end

-- Records the current cell as passable and its front/up/down sides. Inspects cost no fuel;
-- a full map is not an error for movement.
function Pose:record()
  local map, t, p = self.deps.map, self.deps.turtle, self.data.pose
  if not map or not self.data.known then
    return
  end
  map:markPassable(p.x, p.y, p.z)
  map:setSide(p.x, p.y, p.z, p.f + 1, inspectName(t.inspect))
  map:setSide(p.x, p.y, p.z, "up", inspectName(t.inspectUp))
  map:setSide(p.x, p.y, p.z, "down", inspectName(t.inspectDown))
end

-- Core hook: every committed pose is recorded in the map.
Pose.onCommit = Pose.record

-- GPS position in dock-relative axes, or nil. Only usable with an origin recorded at setup.
function Pose:gpsCell()
  local gpsFn, dock = self.deps.gps, self.data.dock
  if type(gpsFn) ~= "function" or not dock or not dock.gpsOrigin then
    return nil
  end
  local x, y, z = gpsFn(M.GPS_TIMEOUT)
  if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then
    return nil
  end
  local o = dock.gpsOrigin
  return M.worldToDock(dock.compass, round(x) - o.x, round(y) - o.y, round(z) - o.z)
end

local function ask(self, question)
  if type(self.deps.ask) ~= "function" then
    return nil
  end
  return self.deps.ask(question)
end

-- "match": all observed sides recorded and equal; "contradict": a recorded side differs.
local function compareCell(fp, seen)
  if not fp then
    return "unsure"
  end
  local all = true
  for side, name in pairs(seen) do
    local want = fp[side]
    if want == nil then
      all = false
    elseif want ~= name then
      return "contradict"
    end
  end
  return all and "match" or "unsure"
end

-- Core hook, after the fuel rule: the map fingerprint, then GPS. Returns the verdict and
-- its source.
function Pose:moveEvidence(pending, from, to)
  local t, map = self.deps.turtle, self.deps.map
  -- Facing is unchanged by a move, so the front side is at from.f in either cell.
  if map then
    local seen = {
      [from.f + 1] = inspectName(t.inspect),
      up = inspectName(t.inspectUp),
      down = inspectName(t.inspectDown),
    }
    local atFrom = compareCell(map:fingerprint(from.x, from.y, from.z), seen)
    local atTo = compareCell(map:fingerprint(to.x, to.y, to.z), seen)
    if atTo == "match" and atFrom == "contradict" then
      return "moved", "fingerprint"
    elseif atFrom == "match" and atTo == "contradict" then
      return "not_moved", "fingerprint"
    end
  end

  local cell = self:gpsCell()
  if cell then
    if samePos(cell, to) then
      return "moved", "gps"
    elseif samePos(cell, from) then
      return "not_moved", "gps"
    end
  end
  return nil
end

-- Core hook: spin in place and compare with the map fingerprint. Nil when the fingerprint
-- cannot decide (undecided then asks).
function Pose:turnEvidence(pending)
  local t, map = self.deps.turtle, self.deps.map
  local from = pending.from
  local target = M.nextPose(from, pending.op)
  local fp = map and map:fingerprint(from.x, from.y, from.z)

  if fp and fp[1] and fp[2] and fp[3] and fp[4] then
    -- An earlier spin was interrupted: the facing may be any of the four.
    local interrupted = pending.spin == true
    pending.spin = true
    if self:save() then
      local seen, spun = {}, true
      for k = 0, 3 do
        seen[k] = inspectName(t.inspect)
        if not t.turnRight() then
          spun = false
          break
        end
      end
      if spun then
        local candidates = interrupted and { 0, 1, 2, 3 } or { from.f, target.f }
        local matches = {}
        for _, c in ipairs(candidates) do
          local ok = true
          for k = 0, 3 do
            if fp[((c + k) % 4) + 1] ~= seen[k] then
              ok = false
            end
          end
          if ok then
            matches[#matches + 1] = c
          end
        end
        if #matches == 1 then
          local f = matches[1]
          return self:settle({ x = from.x, y = from.y, z = from.z, f = f },
            f == from.f and "not_turned" or "turned", "fingerprint")
        end
      else
        return self:giveUp("spin_failed")
      end
    end
  end
  return nil
end

-- Core hook: nothing decided the pose, so ask the operator (a move: the remedy is driving
-- back to the dock and re-zeroing; a turn: which way the turtle faces).
function Pose:undecided(kind, pending)
  if kind == "move" then
    ask(self, { kind = "unknown_pose" })
    return self:giveUp("ask")
  end
  -- GPS cannot tell facing without moving, so an unclear turn asks.
  local from = pending.from
  local dock = self.data.dock
  if dock then
    local answer = ask(self, { kind = "facing", choices = copy(M.COMPASS) })
    local f = M.compassToFacing(dock.compass, answer)
    if f then
      return self:settle({ x = from.x, y = from.y, z = from.z, f = f },
        f == from.f and "not_turned" or "turned", "ask")
    end
  end
  return self:giveUp("ask")
end

local function inspectLandmark(t, dir)
  local fn = dir == "down" and t.inspectDown or t.inspect
  local ok, info = fn()
  if ok and type(info) == "table" and type(info.name) == "string" then
    return info.name
  end
  return nil
end

-- Sets the dock at the current cell: pose {0,0,0,0}, facing 0 = the given compass.
-- world: the dock's F3 coordinates { x, y, z } (optional); without them the GPS position
-- is used when GPS answers. Nothing needs them except goto { world }.
function Pose:setupDock(compass, landmarkDir, world)
  if not COMPASS_INDEX[compass] then
    return false, "bad_compass"
  end
  if not LANDMARK_DIRS[landmarkDir] then
    return false, "bad_landmark_dir"
  end
  if world ~= nil and not validCell(world) then
    return false, "bad_world"
  end
  local name = inspectLandmark(self.deps.turtle, landmarkDir)
  if not name then
    return false, "no_landmark"
  end
  local dock = { compass = compass, landmark = { dir = landmarkDir, name = name } }
  if type(self.deps.gps) == "function" then
    local x, y, z = self.deps.gps(M.GPS_TIMEOUT)
    if type(x) == "number" and type(y) == "number" and type(z) == "number" then
      dock.gpsOrigin = { x = round(x), y = round(y), z = round(z) }
    end
  end
  dock.world = world and { x = world.x, y = world.y, z = world.z } or copy(dock.gpsOrigin)
  self.data = { v = M.VERSION, known = true, pose = { x = 0, y = 0, z = 0, f = 0 }, dock = dock }
  if not self:save() then
    return false, "save_failed"
  end
  self:record()
  return true
end

-- Re-zeroes at the dock once the landmark is seen; compassFacing is where the turtle faces.
function Pose:rezero(compassFacing)
  local dock = self.data.dock
  if not dock then
    return false, "no_dock"
  end
  local f = M.compassToFacing(dock.compass, compassFacing)
  if not f then
    return false, "bad_compass"
  end
  -- A front landmark sits ahead of facing 0; at any other facing the front is not it.
  if dock.landmark.dir == "front" and f ~= 0 then
    return false, "no_landmark"
  end
  if inspectLandmark(self.deps.turtle, dock.landmark.dir) ~= dock.landmark.name then
    return false, "no_landmark"
  end
  self.data.known = true
  self.data.pose = { x = 0, y = 0, z = 0, f = f }
  self.data.pending = nil
  if not self:save() then
    return false, "save_failed"
  end
  self:record()
  return true
end

return M
