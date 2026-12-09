-- Route turtle shared helpers: value checks, item matching and the turtle functions per
-- step direction. No dependencies, so every route module can use it without cycles.
local M = {}

-- Turtle functions and peripheral side per step direction.
M.DIRS = {
  front = { suck = "suck", drop = "drop", inspect = "inspect", dig = "dig", place = "place", attack = "attack", side = "front" },
  up = { suck = "suckUp", drop = "dropUp", inspect = "inspectUp", dig = "digUp", place = "placeUp", attack = "attackUp", side = "top" },
  down = { suck = "suckDown", drop = "dropDown", inspect = "inspectDown", dig = "digDown", place = "placeDown", attack = "attackDown", side = "bottom" },
}
-- Turtle inventory size, and the slots a crafting recipe may use (3x3 grid inside the 4x4).
M.SLOTS = 16
M.GRID_SLOTS = { 1, 2, 3, 5, 6, 7, 9, 10, 11 }
M.IS_GRID = {}
for _, slot in ipairs(M.GRID_SLOTS) do
  M.IS_GRID[slot] = true
end
-- Dock-axis forward vector per facing (0..3 clockwise from the dock's forward): the
-- one source for every route module. The right vector of facing f is VEC[(f + 1) % 4].
M.VEC = { [0] = { x = 0, z = -1 }, [1] = { x = 1, z = 0 }, [2] = { x = 0, z = 1 }, [3] = { x = -1, z = 0 } }
-- Stack size the route modules assume for one slot.
M.STACK = 64
-- Redstone sides.
M.SIDES = { front = true, back = true, left = true, right = true, top = true, bottom = true }

-- Yields to the scheduler so a long loop never hits "Too long without yielding" (a hard
-- wall-clock limit, also in CraftOS-PC, so a busy machine trips loops that are fast when
-- idle). Only this module's private event is pulled: other coroutines (the parallel API)
-- still get every event. A raw pull, so ctrl+T is raised again as "Terminated".
-- M.yields counts the calls (tests).
M.YIELD_EVENT = "route_util_yield"
M.YIELD_EVERY = 64
M.yields = 0
function M.yield()
  M.yields = M.yields + 1
  os.queueEvent(M.YIELD_EVENT)
  if os.pullEventRaw(M.YIELD_EVENT) == "terminate" then
    error("Terminated", 0)
  end
end

-- For loops over long lists: call with the running index; yields every YIELD_EVERY items.
function M.tick(i)
  if i % M.YIELD_EVERY == 0 then
    M.yield()
  end
end

-- Merge sort of a list in place that yields while it works (table.sort cannot yield: its
-- comparator runs across a C-call boundary). lt as for table.sort; stable.
function M.sortYielding(list, lt)
  local n = #list
  local src, dst, work = list, {}, 0
  local width = 1
  while width < n do
    local i = 1
    while i <= n do
      local mid, hi = math.min(i + width, n + 1), math.min(i + 2 * width, n + 1)
      local a, b, k = i, mid, i
      while a < mid and b < hi do
        if lt(src[b], src[a]) then
          dst[k], b = src[b], b + 1
        else
          dst[k], a = src[a], a + 1
        end
        k = k + 1
        work = work + 1
        M.tick(work)
      end
      while a < mid do
        dst[k], a, k = src[a], a + 1, k + 1
      end
      while b < hi do
        dst[k], b, k = src[b], b + 1, k + 1
      end
      i = i + 2 * width
    end
    src, dst = dst, src
    width = width * 2
  end
  if src ~= list then
    for i = 1, n do
      list[i] = src[i]
    end
  end
  return list
end

function M.copy(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for k, v in pairs(value) do
    out[k] = M.copy(v)
  end
  return out
end

function M.isInt(v)
  return type(v) == "number" and v == math.floor(v) and v - v == 0
end

-- Same position and facing; false when either is missing.
function M.samePose(a, b)
  return a ~= nil and b ~= nil and a.x == b.x and a.y == b.y and a.z == b.z and a.f == b.f
end

-- The dock pose: where every job, home trip and re-zero starts from.
M.HOME = { x = 0, y = 0, z = 0, f = 0 }

-- A list without holes.
function M.isList(t)
  if type(t) ~= "table" then
    return false
  end
  local n = 0
  for _ in pairs(t) do
    n = n + 1
  end
  return n == #t
end

-- An item or block name, or a "#tag".
function M.validItem(v)
  return type(v) == "string" and #v <= 256 and v:match("^#?[%w_%-%.]+:[%w_%-%./]+$") ~= nil
end

-- A name the player gives a place, pattern, job or blueprint: 1 to MAX_NAME letters,
-- digits, _ or -.
M.MAX_NAME = 32
function M.validName(v)
  return type(v) == "string" and #v >= 1 and #v <= M.MAX_NAME and v:match("^[%w_%-]+$") ~= nil
end

function M.hasTag(tags, wanted)
  if type(tags) ~= "table" then
    return false
  end
  -- CC:Tweaked shape { ["c:chests"] = true }, or a plain array of tag names.
  if tags[wanted] == true then
    return true
  end
  for _, name in ipairs(tags) do
    if name == wanted then
      return true
    end
  end
  return false
end

-- True when an item/block detail matches item: nil (anything), a name or a "#tag".
function M.itemMatches(info, item)
  if item == nil then
    return true
  end
  if item:sub(1, 1) == "#" then
    return M.hasTag(info.tags, item:sub(2))
  end
  return info.name == item
end

return M
