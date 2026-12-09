-- Route turtle blueprints: blocks the turtle placed while recording, saved relative to the
-- pose where the recording started, and built again bottom-up by the `blueprint { name }`
-- step (route_shapes runs it like a build shape: placeDown from the cell above, resumable
-- by stop index, occupied cells checked live).
--
-- A blueprint is { v = 1, cells = { { dx, dy, dz, item } } } with keyed fields, in the axes
-- of a start pose facing 0: right = +dx, up = +dy, forward = -dz (the same as
-- route_shapes.cells). The library keeps blueprints in route/blueprints.dat.
-- Requires no route_library, route_shapes or route_job (no cycle).
local route_util = require("src.lib.route_util")
local move = require("src.lib.route_shape_move")

local M = {}
M.VERSION = 1
-- Size budget (CraftOS-PC 2.8.3 / CC 1.112, state_stream line format): about 49 bytes per
-- cell on disk. MAX_CELLS per blueprint and MAX_LIBRARY_CELLS for all blueprints together
-- keep the library near 150 KB, inside the 512 KB of route data (see route_map).
M.MAX_CELLS = 2048
M.MAX_LIBRARY_CELLS = 3072
-- Largest offset of a cell from the start, per axis.
M.MAX_OFFSET = 64

local isInt = route_util.isInt
local tick = route_util.tick

local function ckey(c)
  return c.dx .. "," .. c.dy .. "," .. c.dz
end

local function offset(v)
  return isInt(v) and math.abs(v) <= M.MAX_OFFSET
end

-- A plain item name (a blueprint places one exact item per cell, never a tag).
local function plainItem(v)
  return route_util.validItem(v) and v:sub(1, 1) ~= "#"
end

-- A list without holes (route_util.isList), counted with yields: cells can be thousands.
local function cellList(t)
  if type(t) ~= "table" then
    return false
  end
  local n = 0
  for _ in pairs(t) do
    n = n + 1
    tick(n)
  end
  return n == #t
end

-- Copy of a blueprint (cells are flat records), yielding every few cells.
function M.copy(bp)
  local cells = {}
  for i, c in ipairs(bp.cells) do
    cells[i] = { dx = c.dx, dy = c.dy, dz = c.dz, item = c.item }
    tick(i)
  end
  return { v = bp.v, cells = cells }
end

-- True for a well-formed blueprint: version, at most MAX_CELLS distinct cells. Yields
-- while it checks (a few thousand cells in one stretch trip the no-yield limit on a busy
-- machine), so call it only where yielding is allowed (never from a sort comparator).
function M.valid(bp)
  if type(bp) ~= "table" or bp.v ~= M.VERSION or type(bp.cells) ~= "table" or #bp.cells == 0
    or #bp.cells > M.MAX_CELLS or not cellList(bp.cells) then
    return false
  end
  local seen = {}
  for i, c in ipairs(bp.cells) do
    tick(i)
    if type(c) ~= "table" or not (offset(c.dx) and offset(c.dy) and offset(c.dz) and plainItem(c.item)) or seen[ckey(c)] then
      return false
    end
    seen[ckey(c)] = true
  end
  return true
end

-- Cells sorted bottom-up; per layer row by row going forward, alternating left-to-right
-- and right-to-left (serpentine), so the builder moves one cell between neighbours.
function M.order(bp)
  local cells = {}
  for i, c in ipairs(bp.cells) do
    cells[i] = { dx = c.dx, dy = c.dy, dz = c.dz, item = c.item }
    tick(i)
  end
  route_util.sortYielding(cells, function(a, b)
    if a.dy ~= b.dy then
      return a.dy < b.dy
    elseif a.dz ~= b.dz then
      return a.dz > b.dz -- nearer rows (forward = -dz) first
    end
    return a.dx < b.dx
  end)
  local out, i = {}, 1
  local layer, row = nil, 0
  while i <= #cells do
    local j = i
    while j < #cells and cells[j + 1].dy == cells[i].dy and cells[j + 1].dz == cells[i].dz do
      j = j + 1
    end
    if cells[i].dy ~= layer then
      layer, row = cells[i].dy, 0
    end
    row = row + 1
    for k = i, j do
      out[#out + 1] = cells[row % 2 == 1 and k or i + j - k]
      tick(#out)
    end
    i = j + 1
  end
  return out
end

-- Blueprint from recorded placements { dx, dy, dz, item } in recording order. A later
-- placement at the same cell replaces an earlier one; a placement with removed = true (or
-- no item) means the block was taken away again, so the cell is dropped.
function M.fromRecording(placements)
  local at, keys = {}, {}
  for n, p in ipairs(placements or {}) do
    tick(n)
    if type(p) == "table" and offset(p.dx) and offset(p.dy) and offset(p.dz) then
      local k = ckey(p)
      if at[k] == nil then
        keys[#keys + 1] = k
      end
      at[k] = (p.removed ~= true and plainItem(p.item)) and { dx = p.dx, dy = p.dy, dz = p.dz, item = p.item } or false
    end
  end
  local cells = {}
  for n, k in ipairs(keys) do
    tick(n)
    if at[k] then
      cells[#cells + 1] = at[k]
    end
  end
  return { v = M.VERSION, cells = M.order({ cells = cells }) }
end

-- { [item] = count } of the blocks the blueprint places.
function M.materials(bp)
  local out = {}
  for _, c in ipairs(bp.cells) do
    out[c.item] = (out[c.item] or 0) + 1
  end
  return out
end

-- The material list as text, items sorted: "2 minecraft:oak_planks, 1 minecraft:stone".
function M.materialsText(bp)
  local m, items, parts = M.materials(bp), {}, {}
  for item in pairs(m) do
    items[#items + 1] = item
  end
  table.sort(items)
  for i, item in ipairs(items) do
    parts[i] = m[item] .. " " .. item
  end
  return table.concat(parts, ", ")
end

-- Where a build ends, in local cells: the start, or directly above the top cell of the
-- start column when the blueprint has cells there at or above the start (the builder
-- never digs to move, so it cannot go back down through them).
function M.endCell(bp)
  local top
  for _, c in ipairs(bp.cells) do
    if c.dx == 0 and c.dz == 0 and c.dy >= 0 and (top == nil or c.dy > top) then
      top = c.dy
    end
  end
  return { fw = 0, rt = 0, h = top and top + 1 or 0 }
end

-- Build plan in route_shapes' stop format: each stop one move from the one before, the
-- cell above every blueprint cell marked { place = true, item }, ending at M.endCell.
-- Going up happens before moving sideways and going down after, so the turtle travels
-- above what it already built.
function M.plan(bp)
  local stops, cur = {}, { fw = 0, rt = 0, h = 0 }
  for i, c in ipairs(M.order(bp)) do
    tick(i)
    local goal = { fw = -c.dz, rt = c.dx, h = c.dy + 1 }
    local n = #stops
    cur = move.lineTo(stops, cur, goal, goal.h > cur.h and { "h", "fw", "rt" } or { "fw", "rt", "h" })
    if #stops == n then
      stops[#stops + 1] = { fw = cur.fw, rt = cur.rt, h = cur.h }
    end
    stops[#stops].place, stops[#stops].item = true, c.item
  end
  move.lineTo(stops, cur, M.endCell(bp), { "fw", "rt", "h" })
  return stops
end

-- Bounds of a plan (its stops plus the start) with a one-cell margin, cached per plan.
local bounds = setmetatable({}, { __mode = "k" })

function M.inBounds(stops, p)
  local b = bounds[stops]
  if not b then
    b = { fw = { 0, 0 }, rt = { 0, 0 }, h = { 0, 0 } }
    for _, s in ipairs(stops) do
      for axis, r in pairs(b) do
        r[1], r[2] = math.min(r[1], s[axis]), math.max(r[2], s[axis])
      end
    end
    bounds[stops] = b
  end
  for axis, r in pairs(b) do
    if p[axis] < r[1] - 1 or p[axis] > r[2] + 1 then
      return false
    end
  end
  return true
end

return M
