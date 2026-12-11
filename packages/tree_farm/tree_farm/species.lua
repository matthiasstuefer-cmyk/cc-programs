-- tree_farm.species: the species table, its caps and the lookups by item/block name.
-- Spec: docs/superpowers/specs/2026-12-10-tree-farm-design.md ("Species identification", chop routines, "Fuel").
-- Pure data and arithmetic: no turtle or peripheral calls, so it also loads on a normal computer.

local M = {}

local FAMILIES = { column = true, follow = true, plane = true }
local FUEL_SLACK = 20 -- fuelFloor = worstMoves + this

-- Record fields: key, saplings (list), logs (set name -> true), sizes (list), size (default),
-- leafBand, refused (nil or reason), and the functions maxH(size), familyFor(size), freeSlots(size).
local records = {}
local byItem = {}
local byBlock = {}

local function fail(message)
  error("species: " .. message, 3)
end

local function posInt(value)
  return type(value) == "number" and value >= 1 and value % 1 == 0 and value < math.huge
end

-- A field that is one value for every size or a table size -> value.
local function perSize(def, field, sizes, valid, what)
  local source = def[field]
  local out = {}
  for _, size in ipairs(sizes) do
    local value = source
    if type(source) == "table" then
      value = source[size]
    end
    if not valid(value) then
      fail(def.key .. ": " .. what .. " missing or invalid for size " .. size)
    end
    out[size] = value
  end
  return out
end

local function nameList(def, field, mustHave)
  local list = def[field]
  if type(list) ~= "table" or (mustHave and #list == 0) then
    fail(def.key .. ": " .. field .. " must be a non-empty list of names")
  end
  for _, name in ipairs(list) do
    if type(name) ~= "string" or name == "" then
      fail(def.key .. ": " .. field .. " holds a non-string name")
    end
  end
  return list
end

local function build(def)
  if type(def) ~= "table" then
    fail("record must be a table")
  end
  if type(def.key) ~= "string" or def.key == "" then
    fail("record needs a string key")
  end
  local saplings = nameList(def, "saplings", true)
  local logList = nameList(def, "logs", false)
  local sizes = def.sizes or { 1 }
  if type(sizes) ~= "table" or #sizes == 0 then
    fail(def.key .. ": sizes must be a non-empty list")
  end
  for _, size in ipairs(sizes) do
    if size ~= 1 and size ~= 2 then
      fail(def.key .. ": size must be 1 or 2, got " .. tostring(size))
    end
  end
  local families = perSize(def, "family", sizes, function(v) return FAMILIES[v] == true end,
    "family (column, follow or plane)")
  local heights = perSize(def, "maxH", sizes, posInt, "maxH")
  local extras = {}
  for _, size in ipairs(sizes) do
    local extra = def.extraMoves
    if type(extra) == "table" then
      extra = extra[size]
    end
    if extra == nil then
      extra = (families[size] == "column") and 40 or 0
    end
    if type(extra) ~= "number" or extra < 0 or extra % 1 ~= 0 then
      fail(def.key .. ": extraMoves invalid for size " .. size)
    end
    if families[size] == "follow" and extra == 0 then
      fail(def.key .. ": a follow family needs extraMoves (its branch and probe bound)")
    end
    extras[size] = extra
  end
  -- needsCollector: true for a species whose leaf cutting alone does not keep it in saplings (measured, see the
  -- builtin table); one value for every size or a table size -> value; default false
  local needs = {}
  for _, size in ipairs(sizes) do
    local value = def.needsCollector
    if type(value) == "table" then
      value = value[size]
    end
    if value == nil then
      value = false
    end
    if type(value) ~= "boolean" then
      fail(def.key .. ": needsCollector must be true or false for size " .. size)
    end
    needs[size] = value
  end
  local default = def.size or sizes[1]
  local logs = {}
  for _, name in ipairs(logList) do
    logs[name] = true
  end
  local record = {
    key = def.key,
    saplings = saplings,
    logs = logs,
    sizes = sizes,
    size = default,
    leafBand = def.leafBand or 0,
    refused = def.refused,
  }
  local function check(size)
    size = size or default
    if families[size] == nil then
      error("species " .. def.key .. ": size " .. tostring(size) .. " is not allowed", 3)
    end
    return size
  end
  if families[default] == nil then
    fail(def.key .. ": default size " .. tostring(default) .. " is not in sizes")
  end
  if type(record.leafBand) ~= "number" or record.leafBand < 0 then
    fail(def.key .. ": leafBand invalid")
  end
  function record.maxH(size) return heights[check(size)] end
  function record.familyFor(size) return families[check(size)] end
  function record.needsCollector(size) return needs[check(size)] end
  function record.freeSlots(size) return check(size) == 2 and 7 or 3 end
  -- Move cap for a chop: column 2*maxH + leaf moves (40), plane 5*maxH + 4 (+ ring stubs for dark oak),
  -- follow 2*maxH + the branch/probe bound.
  function record.worstMoves(size)
    size = check(size)
    local h = heights[size]
    local family = families[size]
    if family == "plane" then
      return 5 * h + 4 + extras[size]
    end
    return 2 * h + extras[size]
  end
  return record
end

local function register(record)
  for _, name in ipairs(record.saplings) do
    local owner = byItem[name]
    if owner and owner.key ~= record.key then
      error("species " .. record.key .. ": sapling " .. name .. " already belongs to " .. owner.key, 3)
    end
  end
  for name in pairs(record.logs) do
    local owner = byBlock[name]
    if owner and owner.key ~= record.key then
      error("species " .. record.key .. ": log " .. name .. " already belongs to " .. owner.key, 3)
    end
  end
  -- same key again replaces the record and drops its old names
  for index, old in ipairs(records) do
    if old.key == record.key then
      for _, name in ipairs(old.saplings) do
        byItem[name] = nil
        byBlock[name] = nil
      end
      for name in pairs(old.logs) do
        byBlock[name] = nil
      end
      table.remove(records, index)
      break
    end
  end
  records[#records + 1] = record
  for _, name in ipairs(record.saplings) do
    byItem[name] = record
    byBlock[name] = record
  end
  for name in pairs(record.logs) do
    byBlock[name] = record
  end
  return record
end

function M.list()
  local out = {}
  for index, record in ipairs(records) do
    out[index] = record
  end
  return out
end

function M.byItem(name)
  return byItem[name]
end

function M.byKey(key)
  for _, record in ipairs(records) do
    if record.key == key then
      return record
    end
  end
end

function M.byBlock(name)
  return byBlock[name]
end

function M.worstMoves(record, size)
  return record.worstMoves(size)
end

function M.fuelFloor(record, size)
  return record.worstMoves(size) + FUEL_SLACK
end

-- Config `extraSpecies` entries go through here. Fields as in the built-in table below:
-- key, saplings (list), logs (list), sizes, size, family, maxH, extraMoves, leafBand, needsCollector (default false).
function M.extend(def)
  return register(build(def))
end

-- Built-in species (spec "Species identification"). Caps: column 2*maxH + 40; plane 5*maxH + 4;
-- acacia 2*9 + 76 = 94 and cherry 2*8 + 76 = 92 (probe and branch bounds in the spec).
--
-- needsCollector: measured on the probe server 2026-12-10 (CC:Tweaked 1.120.2), no collector, start with 3 saplings,
-- 20-tree target, leaf cutting the only source, single runs. Self-sustaining: birch (20 trees, about 1 sapling per
-- tree) and spruce size 1 (20 trees, about the same). Not: jungle (out after 3 trees), cherry (out after 3, 0
-- gained), acacia (out after 4, 1 gained), spruce size 2 (out after 2, 0 gained). Unmeasured species default to
-- false; the cycle also shows the same notice for any species that runs out of saplings without a collector.
local builtin = {
  { key = "birch", saplings = { "minecraft:birch_sapling" }, logs = { "minecraft:birch_log" },
    family = "column", maxH = 7, leafBand = 4 },
  { key = "spruce", saplings = { "minecraft:spruce_sapling" }, logs = { "minecraft:spruce_log" },
    sizes = { 1, 2 }, family = { "column", "plane" }, maxH = { 8, 29 }, leafBand = 5,
    needsCollector = { [1] = false, [2] = true } },
  { key = "jungle", saplings = { "minecraft:jungle_sapling" }, logs = { "minecraft:jungle_log" },
    family = "column", maxH = 12, leafBand = 4, needsCollector = true },
  { key = "cherry", saplings = { "minecraft:cherry_sapling" }, logs = { "minecraft:cherry_log" },
    family = "follow", maxH = 8, extraMoves = 76, leafBand = 4, needsCollector = true },
  { key = "acacia", saplings = { "minecraft:acacia_sapling" }, logs = { "minecraft:acacia_log" },
    family = "follow", maxH = 9, extraMoves = 76, leafBand = 4, needsCollector = true },
  -- refused in v1 (spec Scope)
  { key = "oak", saplings = { "minecraft:oak_sapling" }, logs = { "minecraft:oak_log" },
    family = "column", maxH = 6, leafBand = 4,
    refused = "big oak 10% of the time, not supported yet; use birch" },
  -- azalea trees are built from oak logs; those names stay with oak
  { key = "azalea", saplings = { "minecraft:azalea", "minecraft:flowering_azalea" }, logs = {},
    family = "follow", maxH = 6, extraMoves = 46, leafBand = 4,
    refused = "needs bone meal, not supported yet" },
  { key = "dark_oak", saplings = { "minecraft:dark_oak_sapling" }, logs = { "minecraft:dark_oak_log" },
    sizes = { 2 }, size = 2, family = "plane", maxH = 9, extraMoves = 128,
    refused = "not supported yet (v2)" },
}

for _, def in ipairs(builtin) do
  -- per-size lists above are positional; turn them into size -> value tables
  if type(def.family) == "table" then
    local families, heights = {}, {}
    for index, size in ipairs(def.sizes) do
      families[size] = def.family[index]
      heights[size] = def.maxH[index]
    end
    def.family, def.maxH = families, heights
  end
  register(build(def))
end

return M
