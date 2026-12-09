-- Route turtle conditions: what a self-running job tests where the turtle stands.
-- A condition is { k = kind, ... }:
--   inv { dir, item?, atLeast?, atMost?, fillAtLeast?, fillAtMost?, present? }
--     counts the matching items in the inventory at dir; fill is the percent of its slots
--     in use (all items). present: with item, true means at least 1 of it, false none;
--     without item, whether there is an inventory at dir at all.
--   block { dir, is?, isNot?, appeared = true?, changed = true? }  air is "minecraft:air";
--     appeared/changed compare with env.snap, taken when the enclosing wait/loop started.
--   redstone { side, on }   fuel { below }   rounds { atLeast }   elapsed { secs }
--   any { conds }   all { conds }   not { cond }
-- suggest(observation) turns what the turtle saw at a chest or block into ready-made
-- conditions ("like now") for the recorder to offer.
-- check returns true/false, or nil, err when it cannot tell (no inventory, no redstone,
-- no snapshot); a job fails on err rather than guess.
local route_util = require("src.lib.route_util")

local M = {}
M.MAX_DEPTH = 4
M.MAX_CONDS = 16
M.AIR = "minecraft:air"

local DIRS = route_util.DIRS
local SIDES = route_util.SIDES
local isInt = route_util.isInt
local validItem = route_util.validItem
local isList = route_util.isList
local itemMatches = route_util.itemMatches

-- Validation ---------------------------------------------------------------------------

local function count(v)
  return v == nil or (isInt(v) and v >= 0)
end

local function percent(v)
  return v == nil or (type(v) == "number" and v >= 0 and v <= 100)
end

local LEAVES = {
  inv = function(c)
    local tests = c.atLeast ~= nil or c.atMost ~= nil or c.fillAtLeast ~= nil or c.fillAtMost ~= nil
    return DIRS[c.dir] ~= nil and (c.item == nil or validItem(c.item)) and count(c.atLeast) and count(c.atMost)
      and percent(c.fillAtLeast) and percent(c.fillAtMost)
      and (c.present == nil or type(c.present) == "boolean") and (tests or c.present ~= nil)
      and not (c.present == false and c.item == nil and tests)
      -- none of the item and at least one of it can never both hold
      and not (c.present == false and c.item ~= nil and type(c.atLeast) == "number" and c.atLeast > 0)
  end,
  block = function(c)
    local ok = function(v)
      return v == nil or validItem(v)
    end
    return DIRS[c.dir] ~= nil and ok(c.is) and ok(c.isNot) and (c.appeared == nil or c.appeared == true)
      and (c.changed == nil or c.changed == true) and (c.is or c.isNot or c.appeared or c.changed) ~= nil
  end,
  redstone = function(c)
    return SIDES[c.side] ~= nil and type(c.on) == "boolean"
  end,
  fuel = function(c)
    return isInt(c.below) and c.below >= 0
  end,
  rounds = function(c)
    return isInt(c.atLeast) and c.atLeast >= 0
  end,
  elapsed = function(c)
    return type(c.secs) == "number" and c.secs >= 0
  end,
}

-- ok, or nil, err. depth is this condition's nesting depth (1 for the top).
function M.validate(cond, depth, maxDepth)
  depth = depth or 1
  maxDepth = maxDepth or M.MAX_DEPTH
  if depth > maxDepth then
    return nil, "condition nested too deep (limit " .. maxDepth .. ")"
  end
  if type(cond) ~= "table" then
    return nil, "condition is not a table"
  end
  local k = cond.k
  if k == "any" or k == "all" then
    if not isList(cond.conds) or #cond.conds == 0 or #cond.conds > M.MAX_CONDS then
      return nil, k .. " needs 1 to " .. M.MAX_CONDS .. " conditions"
    end
    for _, c in ipairs(cond.conds) do
      local ok, err = M.validate(c, depth + 1, maxDepth)
      if not ok then
        return nil, err
      end
    end
    return true
  elseif k == "not" then
    return M.validate(cond.cond, depth + 1, maxDepth)
  end
  if not (LEAVES[k] and LEAVES[k](cond)) then
    return nil, "bad " .. tostring(k) .. " condition"
  end
  return true
end

-- Visits every leaf condition.
local function leaves(cond, fn)
  if cond.k == "any" or cond.k == "all" then
    for _, c in ipairs(cond.conds) do
      leaves(c, fn)
    end
  elseif cond.k == "not" then
    leaves(cond.cond, fn)
  else
    fn(cond)
  end
end

-- True when the condition only changes on redstone events: no polling needed.
function M.events(cond)
  local only = true
  leaves(cond, function(c)
    if c.k ~= "redstone" and c.k ~= "rounds" then
      only = false
    end
  end)
  return only
end

-- Directions whose block appeared/changed tests need a snapshot, added to set.
function M.snapDirs(cond, set)
  set = set or {}
  leaves(cond, function(c)
    if c.k == "block" and (c.appeared or c.changed) then
      set[c.dir] = true
    end
  end)
  return set
end

-- Checking -----------------------------------------------------------------------------

local function blockAt(t, dir)
  local ok, info = t[DIRS[dir].inspect]()
  if not ok or type(info) ~= "table" or type(info.name) ~= "string" then
    return M.AIR, { name = M.AIR, tags = {} }
  end
  return info.name, info
end

-- Snapshot of the blocks at dirs: { [dir] = name } (air is M.AIR). Saved in job state.
function M.snapshotDirs(dirs, env)
  local out = {}
  for dir in pairs(dirs) do
    out[dir] = (blockAt(env.turtle, dir))
  end
  return out
end

function M.snapshot(cond, env)
  return M.snapshotDirs(M.snapDirs(cond), env)
end

local function invCheck(c, env)
  local per = env.peripheral
  local inv = type(per) == "table" and type(per.wrap) == "function" and per.wrap(DIRS[c.dir].side)
  if not inv or type(inv.list) ~= "function" then
    if c.present ~= nil and c.item == nil then
      return c.present == false
    end
    return nil, "no_inventory"
  end
  if c.present == false and c.item == nil then
    return false
  end
  local n, used = 0, 0
  local tags = c.item ~= nil and c.item:sub(1, 1) == "#" and type(inv.getItemDetail) == "function"
  for slot, stack in pairs(inv.list()) do
    used = used + 1
    if tags then
      stack = inv.getItemDetail(slot) or stack
    end
    if itemMatches(stack, c.item) then
      n = n + stack.count
    end
  end
  if (c.atLeast and n < c.atLeast) or (c.atMost and n > c.atMost) then
    return false
  end
  if c.item ~= nil and c.present ~= nil and (n > 0) ~= c.present then
    return false
  end
  if c.fillAtLeast or c.fillAtMost then
    local size = type(inv.size) == "function" and inv.size() or 0
    local fill = size > 0 and used * 100 / size or 100
    if (c.fillAtLeast and fill < c.fillAtLeast) or (c.fillAtMost and fill > c.fillAtMost) then
      return false
    end
  end
  return true
end

local function blockCheck(c, env)
  local name, info = blockAt(env.turtle, c.dir)
  if c.is and not itemMatches(info, c.is) then
    return false
  end
  if c.isNot and itemMatches(info, c.isNot) then
    return false
  end
  if c.appeared or c.changed then
    local seen = type(env.snap) == "table" and env.snap[c.dir]
    if type(seen) ~= "string" then
      return nil, "no_snapshot"
    end
    if c.appeared and not (seen == M.AIR and name ~= M.AIR) then
      return false
    end
    if c.changed and seen == name then
      return false
    end
  end
  return true
end

local CHECKS = {
  inv = invCheck,
  block = blockCheck,
  redstone = function(c, env)
    local rs = env.redstone
    if type(rs) ~= "table" or type(rs.getInput) ~= "function" then
      return nil, "no_redstone"
    end
    return rs.getInput(c.side) == c.on
  end,
  fuel = function(c, env)
    local level = env.turtle.getFuelLevel()
    return type(level) == "number" and level < c.below
  end,
  rounds = function(c, env)
    return (env.rounds or 0) >= c.atLeast
  end,
  elapsed = function(c, env)
    return env.now() - (env.startedAt or env.now()) >= c.secs
  end,
}

-- true/false, or nil, err. env = { turtle, redstone, peripheral, now, snap, rounds, startedAt }.
function M.check(cond, env)
  local k = cond.k
  if k == "any" or k == "all" then
    local want = k == "any"
    for _, c in ipairs(cond.conds) do
      local v, err = M.check(c, env)
      if v == nil then
        return nil, err
      end
      if v == want then
        return want
      end
    end
    return not want
  elseif k == "not" then
    local v, err = M.check(cond.cond, env)
    if v == nil then
      return nil, err
    end
    return not v
  end
  return CHECKS[k](cond, env)
end

-- Suggestions ----------------------------------------------------------------------------

-- Widest label the pocket screen shows.
M.LABEL_COLUMNS = 26
-- Most per-item and per-tag entries a suggestion list holds.
M.MAX_ITEM_SUGGESTIONS = 8
M.MAX_TAG_SUGGESTIONS = 5

-- prefix .. name as a label of at most LABEL_COLUMNS: the full name if it fits, else
-- without its namespace, else cut.
local function fit(prefix, name)
  local label = prefix .. name
  if #label > M.LABEL_COLUMNS then
    label = prefix .. (name:match("^#?[^:]*:(.*)$") or name)
  end
  return label:sub(1, M.LABEL_COLUMNS)
end

-- Sorted names of a tag table: CC's { ["c:crops"] = true } or a plain array.
local function tagNames(tags)
  local out = {}
  if type(tags) == "table" then
    for k, v in pairs(tags) do
      local name = type(k) == "string" and v == true and k or (type(v) == "string" and v or nil)
      if name and validItem("#" .. name) then
        out[#out + 1] = name
      end
    end
  end
  table.sort(out)
  return out
end

local function suggestInventory(o)
  local list = {}
  local function add(label, cond)
    list[#list + 1] = { label = label, cond = cond }
  end
  add("empty", { k = "inv", dir = o.dir, atMost = 0 })
  add("not empty", { k = "inv", dir = o.dir, atLeast = 1 })
  add("full", { k = "inv", dir = o.dir, fillAtLeast = 100 })
  local totals, names, used = {}, {}, 0
  for _, stack in ipairs(type(o.slots) == "table" and o.slots or {}) do
    if type(stack) == "table" and validItem(stack.name) and isInt(stack.count) and stack.count > 0 then
      used = used + 1
      if not totals[stack.name] then
        names[#names + 1] = stack.name
      end
      totals[stack.name] = (totals[stack.name] or 0) + stack.count
    end
  end
  table.sort(names)
  for i = 1, math.min(#names, M.MAX_ITEM_SUGGESTIONS) do
    local n = totals[names[i]]
    add(fit("at least " .. n .. " ", names[i]:match("^[^:]*:(.*)$")), { k = "inv", dir = o.dir, item = names[i], atLeast = n })
  end
  local pct = isInt(o.size) and o.size > 0 and math.floor(used * 100 / o.size) or 0
  if pct > 0 and pct < 100 then
    add("fill at least " .. pct .. "%", { k = "inv", dir = o.dir, fillAtLeast = pct })
  end
  add("changes", { k = "block", dir = o.dir, changed = true })
  return list
end

local function suggestBlock(o)
  if not validItem(o.name) then
    return {}
  end
  local list = {
    { label = fit("is ", o.name), cond = { k = "block", dir = o.dir, is = o.name } },
    { label = fit("is not ", o.name), cond = { k = "block", dir = o.dir, isNot = o.name } },
    { label = "changes", cond = { k = "block", dir = o.dir, changed = true } },
  }
  if o.name == M.AIR then
    list[#list + 1] = { label = "appears", cond = { k = "block", dir = o.dir, appeared = true } }
  end
  local names = tagNames(o.tags)
  for i = 1, math.min(#names, M.MAX_TAG_SUGGESTIONS) do
    list[#list + 1] = { label = fit("is ", "#" .. names[i]), cond = { k = "block", dir = o.dir, is = "#" .. names[i] } }
  end
  return list
end

-- observation: { kind = "inv", dir, slots = { { name, count } }, size } or
-- { kind = "block", dir, name, state, tags }. Returns { { label, cond } } (empty for a
-- bad observation); every cond passes validate and every label fits LABEL_COLUMNS. A
-- block's state is not offered: no condition tests it.
function M.suggest(observation)
  if type(observation) ~= "table" or DIRS[observation.dir] == nil then
    return {}
  end
  if observation.kind == "inv" then
    return suggestInventory(observation)
  elseif observation.kind == "block" then
    return suggestBlock(observation)
  end
  return {}
end

return M
