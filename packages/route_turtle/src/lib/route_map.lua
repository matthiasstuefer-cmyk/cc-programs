-- Sparse cell map for the route turtle: passable cells, temporarily blocked
-- cells and per-cell neighbour fingerprints, persisted through state.lua in its compact
-- line format (state_stream), which yields while it saves and loads.
--
-- Size budget (measured in CraftOS-PC 2.8.3 / CC 1.112, line format): about 92 bytes per
-- visited cell (three named fingerprint sides), 148.8 with all six (the worst case). Route
-- data (map + library + job state) may use 512 KB (524,288 B) of a turtle's ~1 MB disk:
-- all blueprints (3,072 cells x 48.6 B = 149,299 B) and 24,576 B for places, patterns,
-- jobs, job state and results leave 350,413 B. A save keeps the old map until its .tmp
-- copy is complete, so the map needs room twice: 350,413 / (2 x 148.8) = 1,177 cells.
-- MAX_CAP rounds that down; every cap (config mapCap included) is clamped to it. A full
-- map refuses new cells (mapFull in status).
local state = require("turtle_lib.state")

local M = {}
M.VERSION = 1
M.MAX_CAP = 1150
M.DEFAULT_CAP = M.MAX_CAP
M.DEFAULT_BLOCKED_TTL = 600

local Map = {}
Map.__index = Map

local function key(x, y, z)
  return x .. "," .. y .. "," .. z
end

-- Counts a change and tells the owner (map.onChange, set by route_service for its save
-- cadence).
local function changed(self)
  self.changes = self.changes + 1
  if self.onChange then
    self.onChange()
  end
end

local function validSide(side)
  return side == 1 or side == 2 or side == 3 or side == 4 or side == "up" or side == "down"
end

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Map)
  local cap = tonumber(opts.cap) or M.DEFAULT_CAP
  self.cap = math.max(0, math.min(math.floor(cap), M.MAX_CAP)) -- older configs said 20000
  self.blockedTtl = opts.blockedTtl or M.DEFAULT_BLOCKED_TTL
  self.cells = {}
  self.n = 0
  self.changes = 0
  return self
end

function M.migrate(data)
  if type(data) ~= "table" then
    return nil, "route map data is not a table"
  end
  if data.v ~= M.VERSION then
    return nil, "unsupported route map version " .. tostring(data.v)
  end
  if type(data.cells) ~= "table" then
    return nil, "route map has no cells table"
  end
  return data
end

function M.load(path, opts)
  local data = state.load(path, { v = M.VERSION, cells = {} })
  local migrated, err = M.migrate(data)
  if not migrated then
    return nil, err
  end
  local m = M.new(opts)
  for k, cell in pairs(migrated.cells) do
    if type(k) == "string" and type(cell) == "table" then
      m.cells[k] = cell
      m.n = m.n + 1
    end
  end
  return m
end

function Map:save(path)
  return state.save(path, { v = M.VERSION, cells = self.cells }, { stream = true })
end

-- Counts every change to the map (new cell, state, block name, fingerprint side): fuel
-- estimates cached against it and the bounded save cadence use it.
function Map:version()
  return self.changes
end

function Map:count()
  return self.n
end

function Map:full()
  return self.n >= self.cap
end

function Map:get(x, y, z)
  return self.cells[key(x, y, z)]
end

-- Returns the cell for x,y,z, creating it unless the map is full.
function Map:ensure(x, y, z)
  local k = key(x, y, z)
  local cell = self.cells[k]
  if cell then
    return cell
  end
  if self.n >= self.cap then
    return nil, "map_full"
  end
  cell = { s = "p" }
  self.cells[k] = cell
  self.n = self.n + 1
  changed(self)
  return cell
end

function Map:markPassable(x, y, z)
  local cell, err = self:ensure(x, y, z)
  if not cell then
    return false, err
  end
  if cell.s ~= "p" or cell.name ~= nil or cell.t ~= nil or cell.ttl ~= nil then
    changed(self)
  end
  cell.s = "p"
  cell.name = nil
  cell.t = nil
  cell.ttl = nil
  return true
end

-- ttl: seconds the mark lasts (default blockedTtl); entity and unknown causes pass a
-- short one, so a passing mob does not close a route for long.
function Map:markBlocked(x, y, z, name, now, ttl)
  local cell, err = self:ensure(x, y, z)
  if not cell then
    return false, err
  end
  cell.s = "b"
  cell.name = name
  cell.t = now
  cell.ttl = ttl ~= self.blockedTtl and ttl or nil
  changed(self)
  return true
end

-- Blocked while now - t <= its ttl (blockedTtl unless the mark has its own); the cell
-- keeps its block name afterwards.
function Map:isBlocked(x, y, z, now)
  local cell = self.cells[key(x, y, z)]
  if not cell or cell.s ~= "b" then
    return false
  end
  return (now - (cell.t or 0)) <= (cell.ttl or self.blockedTtl)
end

function Map:setSide(x, y, z, side, name)
  if not validSide(side) then
    error("invalid fingerprint side " .. tostring(side), 2)
  end
  local cell, err = self:ensure(x, y, z)
  if not cell then
    return false, err
  end
  cell.fp = cell.fp or {}
  if cell.fp[side] ~= name then
    cell.fp[side] = name
    changed(self)
  end
  return true
end

function Map:fingerprint(x, y, z)
  local cell = self.cells[key(x, y, z)]
  if not cell then
    return nil
  end
  local out = {}
  for side, name in pairs(cell.fp or {}) do
    out[side] = name
  end
  return out
end

return M
