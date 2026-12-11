-- crop_farm.route: compiles the fixed overhead route from a validated config and a profile.
-- Dock-relative frame: home is cell 1 at { x = 0, y = 0, z = 0 }, facing f = 0 (-z, turtle_lib.util.VEC).
-- Cruise cells are unit steps at y = 0; the first station is one step forward. Each row runs its
-- sites sitePitch apart; at a row end the route crosses rowPitch cells toward dock-right (+x) and
-- the next row runs back. Every cruise cell is one move from the last, so travel is outward or
-- reverse along the same cells and never uses `back`: the turtle turns to face the next cell.
-- Layers below cruise: third segment / crop y = -1, second -2, base -3. The lowered column visit is y = -1.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local config = require("crop_farm.config")
local profiles = require("crop_farm.profiles")

local isInt, VEC = util.isInt, util.VEC

local M = {}

-- Bump when the cell or site layout changes: a saved route with another revision is held.
M.REVISION = 1
M.CRUISE_Y = 0
M.LOWER_Y = -1
M.CROP_Y = -1

local FAMILIES = { age = true, column = true, fruit = true }

local function checkProfile(profile)
  if type(profile) ~= "table" or not FAMILIES[profile.family] then return nil, "profile: unknown family" end
  if not isInt(profile.sitePitch) or profile.sitePitch < 1 or profile.sitePitch > 3
    or not isInt(profile.rowPitch) or profile.rowPitch < 1 or profile.rowPitch > 3 then
    return nil, "profile: pitches must be whole numbers, 1 to 3"
  end
  return true
end

local function sortedKeys(set)
  local out = {}
  for key in pairs(set or {}) do out[#out + 1] = key end
  table.sort(out)
  return out
end

-- One field value, unambiguous: "~" for nil, else length:text, so no value can run into its
-- neighbour or imitate an absent one.
local function enc(value)
  if value == nil then return "~" end
  local text = tostring(value)
  return #text .. ":" .. text
end

local function encList(values)
  local out = {}
  for i, value in ipairs(values) do out[i] = enc(value) end
  return "[" .. table.concat(out, ",") .. "]"
end

-- Canonical text of the geometry and the profile's safety data; runtime options (poll, seed
-- reserve, collector, fuel, core and status options) are left out. Exact text, no hash, so two
-- different layouts never share a fingerprint.
local function fingerprint(cfg, profile)
  local dock = cfg.dock
  local drops = {}
  for i, drop in ipairs(profile.drops or {}) do
    drops[i] = encList({ drop.id, drop.count, drop.stackLimit })
  end
  local evidence = profile.evidence
  local versions = evidence and evidence.versions
  return table.concat({
    "route=" .. enc(M.REVISION),
    "crop=" .. enc(cfg.crop),
    "size=" .. encList({ cfg.length, cfg.rows }),
    "dock=" .. encList({ dock.x, dock.y, dock.z, dock.f, dock.markerId }),
    "family=" .. enc(profile.family),
    "block=" .. enc(profile.blockId),
    "age=" .. enc(profile.matureAge),
    "seed=" .. encList({ profile.seedId, profile.seedStack }),
    "out=" .. encList(sortedKeys(profile.outputIds)),
    "soil=" .. encList(sortedKeys(profile.soilIds)),
    "pitch=" .. encList({ profile.sitePitch, profile.rowPitch, profile.maxDigs }),
    "layers=" .. encList(profile.layers or {}),
    "tool=" .. enc(profile.tool),
    "drops=[" .. table.concat(drops, ",") .. "]",
    "evidence=" .. encList({ evidence and evidence.id, versions and versions.cct, versions and versions.ap }),
  }, ";")
end

-- Route = { cells, sites, family, fingerprint, revision }. Site = { index, row, column, cell, target, stem? }:
-- cell indexes cells; target is the crop (third segment for columns) cell below the visit; stem is
-- the fruit stem one cell right of the target (dock-right, +x), only for fruit.
-- Returns nil, reason for a config or profile that does not validate.
function M.compile(cfg, profile)
  local ok, why = checkProfile(profile)
  if not ok then return nil, why end
  local valid, reason = config.validate(cfg, profile)
  if not valid then return nil, reason end
  cfg = valid

  local cells = { { x = 0, y = M.CRUISE_Y, z = 0 } }
  local sites = {}
  local x, z = 0, 0
  local function step(dx, dz)
    x, z = x + dx, z + dz
    cells[#cells + 1] = { x = x, y = M.CRUISE_Y, z = z }
  end

  step(0, -1)
  for row = 1, cfg.rows do
    local dz = row % 2 == 1 and -1 or 1
    for j = 1, cfg.length do
      if j > 1 then
        for _ = 1, profile.sitePitch do step(0, dz) end
      end
      local site = {
        index = #sites + 1, row = row,
        column = row % 2 == 1 and j or (cfg.length + 1 - j),
        cell = #cells,
        target = { x = x, y = M.CROP_Y, z = z },
      }
      if profile.family == "fruit" then site.stem = { x = x + 1, y = M.CROP_Y, z = z } end
      sites[#sites + 1] = site
    end
    if row < cfg.rows then
      for _ = 1, profile.rowPitch do step(1, 0) end
    end
  end
  return { cells = cells, sites = sites, family = profile.family, fingerprint = fingerprint(cfg, profile),
    revision = M.REVISION }
end

local function checkRoute(route)
  return type(route) == "table" and type(route.cells) == "table" and #route.cells >= 2
    and type(route.sites) == "table"
end

local function checkCell(route, cell)
  return isInt(cell) and cell >= 1 and cell <= #route.cells
end

local function facingOf(dx, dz)
  for f = 0, 3 do
    if VEC[f].x == dx and VEC[f].z == dz then return f end
  end
end

local function turns(current, wanted, out, cellIndex, at)
  local diff = (wanted - current) % 4
  local op = diff == 3 and "turnLeft" or "turnRight"
  for _ = 1, diff == 3 and 1 or diff do
    local to = pose.nextPose(at, op)
    out[#out + 1] = { op = op, from = at, to = to, cell = cellIndex }
    at = to
  end
  return at
end

-- Steps from cruise cell fromCell, facing fromFacing, to toCell, ending facing toFacing (nil: as
-- it arrives). Travel is along the cells outward (toCell > fromCell) or in reverse, each move a
-- forward after the turns that face the next cell. nil, reason for bad input.
function M.leg(route, fromCell, toCell, fromFacing, toFacing)
  if not checkRoute(route) then return nil, "route: not a route" end
  if not checkCell(route, fromCell) or not checkCell(route, toCell) then return nil, "leg: cell out of range" end
  if not pose.validFacing(fromFacing) or (toFacing ~= nil and not pose.validFacing(toFacing)) then
    return nil, "leg: facing must be 0 to 3"
  end
  local steps = {}
  local origin = route.cells[fromCell]
  local at = { x = origin.x, y = origin.y, z = origin.z, f = fromFacing }
  local dir = toCell >= fromCell and 1 or -1
  local cell = fromCell
  while cell ~= toCell do
    local nextCell = cell + dir
    local here, there = route.cells[cell], route.cells[nextCell]
    local f = facingOf(there.x - here.x, there.z - here.z)
    if not f or there.y ~= here.y then return nil, "leg: cells are not one step apart" end
    at = turns(at.f, f, steps, cell, at)
    local to = pose.nextPose(at, "forward")
    if to.x ~= there.x or to.y ~= there.y or to.z ~= there.z then return nil, "leg: route does not match its cells" end
    steps[#steps + 1] = { op = "forward", from = at, to = to, cell = nextCell }
    at, cell = to, nextCell
  end
  if toFacing ~= nil then turns(at.f, toFacing, steps, cell, at) end
  return steps
end

-- The vertical step at a column visit's cruise cell facing `facing`: "down" lowers to the lower
-- visit (y = -1), "up" returns to cruise. Its cell is the same cruise index. Only compiled
-- column visit cells qualify: never the dock, a transit cell or another crop family.
function M.vertical(route, cell, op, facing)
  if not checkRoute(route) or not checkCell(route, cell) then return nil, "vertical: cell out of range" end
  if route.family ~= "column" then return nil, "vertical: only column crops lower" end
  local visit = false
  for _, site in ipairs(route.sites) do
    if site.cell == cell then visit = true break end
  end
  if not visit then return nil, "vertical: not a column visit cell" end
  if op ~= "up" and op ~= "down" then return nil, "vertical: op must be up or down" end
  if not pose.validFacing(facing) then return nil, "vertical: facing must be 0 to 3" end
  local c = route.cells[cell]
  local from = { x = c.x, y = op == "down" and M.CRUISE_Y or M.LOWER_Y, z = c.z, f = facing }
  return { op = op, from = from, to = pose.nextPose(from, op), cell = cell }
end

-- Moves (fuel) to get home from cruise cell `cell`: one forward per cell back, plus the ascent
-- when lowered. Turns cost no fuel.
function M.returnMoves(route, cell, lowered)
  if not checkRoute(route) or not checkCell(route, cell) then return nil, "returnMoves: cell out of range" end
  if lowered ~= nil and type(lowered) ~= "boolean" then return nil, "returnMoves: lowered must be true or false" end
  return cell - 1 + (lowered and 1 or 0)
end

-- Fuel the plain route still needs from cruise cell `cell` while visit `nextVisit` is the cursor: the walk
-- on to the last site and the full way home, `vertical` (0 to 2) vertical moves still pending at the
-- current column visit, two for each column visit after it, plus margin. Turns are free.
function M.fuelNeeded(route, profile, cell, nextVisit, margin, vertical)
  if not checkRoute(route) or #route.sites == 0 then return nil, "fuelNeeded: not a route" end
  if type(profile) ~= "table" or not FAMILIES[profile.family] then return nil, "fuelNeeded: unknown family" end
  if not isInt(nextVisit) or nextVisit < 1 or nextVisit > #route.sites then
    return nil, "fuelNeeded: nextVisit out of range"
  end
  if not profiles.safeInt(margin) or margin < 0 then
    return nil, "fuelNeeded: margin must be a whole number, 0 to " .. profiles.SAFE_INT
  end
  if not isInt(vertical) or vertical < 0 or vertical > 2 then return nil, "fuelNeeded: vertical must be 0 to 2" end
  local last = route.sites[#route.sites].cell
  if not checkCell(route, cell) or cell > last then return nil, "fuelNeeded: cell out of range" end
  local need = (last - cell) + (last - 1) + margin
  if profile.family == "column" then need = need + vertical + 2 * (#route.sites - nextVisit) end
  return need
end

-- Fuel needed to leave home for visit nextVisit (1 for a fresh pass, later for a resupply
-- departure that replays to the saved visit): the walk out to the last site and back, plus up to
-- two vertical moves for each column visit still to do (the saved visit included, lowered or not),
-- plus margin. Turns are free.
function M.fuelFloor(route, profile, nextVisit, margin)
  local column = type(profile) == "table" and profile.family == "column"
  return M.fuelNeeded(route, profile, 1, nextVisit, margin, column and 2 or 0)
end

return M
