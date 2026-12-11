-- crop_farm.profiles: the pinned crop table. Every profile is candidate data (block ids, ages,
-- planting items) taken from the design; tools, substrate details, worst drops and stack limits
-- come only from probe evidence, bound by profiles.get(key, evidence). A profile without
-- evidence is unqualified: later tasks refuse live work until it is bound.
-- Profile = { key, family, blockId, matureAge?, seedId?, seedStack?, outputIds, soilIds, sitePitch,
-- rowPitch, maxDigs, layers?, drops?, tool?, evidence? }. outputIds and soilIds are { [id] = true }.
-- outputIds are products only; seedId is the planting item, delivered only above the reserve.
-- soilIds is empty where no substrate is pinned yet.
local util = require("turtle_lib.util")

local copy, isInt = util.copy, util.isInt

local M = {}

local function set(...)
  local out = {}
  for i = 1, select("#", ...) do out[(select(i, ...))] = true end
  return out
end

-- Age crops: contiguous rows, one cut per visit, replanted from the drops.
-- Columns: bases two apart both ways, one cut per layer (third, then second) and one descent/ascent.
-- Fruit: stations every two cells, rows three apart, one cut per visit, the stem is never touched.
local TABLE = {
  wheat = { family = "age", blockId = "minecraft:wheat", matureAge = 7, seedId = "minecraft:wheat_seeds",
    outputIds = set("minecraft:wheat") },
  carrots = { family = "age", blockId = "minecraft:carrots", matureAge = 7, seedId = "minecraft:carrot",
    outputIds = set("minecraft:carrot") },
  potatoes = { family = "age", blockId = "minecraft:potatoes", matureAge = 7, seedId = "minecraft:potato",
    outputIds = set("minecraft:potato", "minecraft:poisonous_potato") },
  beetroot = { family = "age", blockId = "minecraft:beetroots", matureAge = 3, seedId = "minecraft:beetroot_seeds",
    outputIds = set("minecraft:beetroot") },
  sugar_cane = { family = "column", blockId = "minecraft:sugar_cane", outputIds = set("minecraft:sugar_cane") },
  cactus = { family = "column", blockId = "minecraft:cactus", outputIds = set("minecraft:cactus") },
  melon = { family = "fruit", blockId = "minecraft:melon", outputIds = set("minecraft:melon_slice") },
  pumpkin = { family = "fruit", blockId = "minecraft:pumpkin", outputIds = set("minecraft:pumpkin") },
}

local FAMILY = {
  age = { sitePitch = 1, rowPitch = 1, maxDigs = 1, soilIds = set("minecraft:farmland") },
  column = { sitePitch = 2, rowPitch = 2, maxDigs = 2, layers = { 3, 2 }, soilIds = {} },
  fruit = { sitePitch = 2, rowPitch = 3, maxDigs = 1, soilIds = {} },
}

-- Follow-up profiles are named so selecting one is an explicit refusal, not an unknown key.
local FOLLOW_UP = set("nether_wart", "sweet_berries", "sweet_berry_bush", "cocoa", "cabbage", "tomato", "onion", "rice")

local ORDER = { "wheat", "carrots", "potatoes", "beetroot", "sugar_cane", "cactus", "melon", "pumpkin" }


function M.keys()
  local out = {}
  for i, key in ipairs(ORDER) do out[i] = key end
  return out
end

-- A namespaced id: "namespace:path", lowercase, no spaces.
function M.validId(id)
  return type(id) == "string" and #id <= 100 and string.find(id, "^[a-z0-9_.-]+:[a-z0-9_./-]+$") ~= nil
end

-- Persistence-safety limit, not a policy cap: CraftOS-PC's serializer and the route fingerprint
-- write numbers as text, and integers beyond about 1e14 lose digits. Every integer accepted into a
-- config, a dock or evidence stays within +-SAFE_INT so it saves, loads and fingerprints exactly.
M.SAFE_INT = 999999999

function M.safeInt(n)
  return isInt(n) and n >= -M.SAFE_INT and n <= M.SAFE_INT
end

local function isStack(n)
  return M.safeInt(n) and n >= 1
end

-- True for a table whose keys are exactly 1..n (no holes, no extra keys).
function M.isList(list)
  if type(list) ~= "table" then return false end
  local n = 0
  for _ in pairs(list) do n = n + 1 end
  for i = 1, n do
    if list[i] == nil then return false end
  end
  return true
end

local function checkDrops(drops)
  if not M.isList(drops) or #drops == 0 then return nil, "drops must be a non-empty list" end
  local out = {}
  for i, drop in ipairs(drops) do
    if type(drop) ~= "table" or not M.validId(drop.id) or not M.safeInt(drop.count) or drop.count < 1
      or not isStack(drop.stackLimit) then
      return nil, "drops[" .. i .. "] needs id, count and stackLimit (whole numbers, 1 to " .. M.SAFE_INT .. ")"
    end
    out[i] = { id = drop.id, count = drop.count, stackLimit = drop.stackLimit }
  end
  return out
end

local function checkIdSet(ids, what)
  if not M.isList(ids) then return nil, what .. " must be a list of ids" end
  local out = {}
  for _, id in ipairs(ids) do
    if not M.validId(id) then return nil, what .. " must be a list of ids" end
    out[id] = true
  end
  return out
end

-- Evidence is { id, versions = { cct, ap? }, tool, drops, nativeIsolation, seedStack?, placement?, soilIds?, geometry? };
-- complete or refused. nativeIsolation: the native drops stay out of the reserved slot 16 (every crop); placement: exact
-- planting was proven (age crops); soilIds and geometry: the valid soil and the layout (column and fruit crops).
-- qualification.gaps reports readiness through this same function, so binding and readiness cannot disagree.
local function bind(profile, evidence)
  if type(evidence) ~= "table" then return nil, "evidence must be a table" end
  if type(evidence.id) ~= "string" or evidence.id == "" or #evidence.id > 100 then
    return nil, "evidence needs an id"
  end
  local versions = evidence.versions
  if type(versions) ~= "table" or type(versions.cct) ~= "string" or versions.cct == ""
    or (versions.ap ~= nil and (type(versions.ap) ~= "string" or versions.ap == "")) then
    return nil, "evidence needs the pack versions"
  end
  if evidence.tool ~= "bare" and not M.validId(evidence.tool) then
    return nil, "evidence tool must be bare or an item id"
  end
  local drops, why = checkDrops(evidence.drops)
  if not drops then return nil, "evidence " .. why end
  for _, drop in ipairs(drops) do
    if not profile.outputIds[drop.id] and drop.id ~= profile.seedId then
      return nil, "evidence drops must be products or the planting item of this crop"
    end
  end
  if profile.family == "age" then
    if not isStack(evidence.seedStack) then return nil, "evidence needs the seed stack limit (a whole number, 1 to " .. M.SAFE_INT .. ")" end
    profile.seedStack = evidence.seedStack
  elseif evidence.seedStack ~= nil then
    return nil, "evidence seedStack is only for crops that replant"
  end
  if evidence.nativeIsolation ~= true then return nil, "evidence needs the native-drop isolation proof" end
  if profile.family == "age" then
    if evidence.placement ~= true then return nil, "evidence needs the exact placement proof" end
  else
    if evidence.geometry ~= true then return nil, "evidence needs the qualified geometry" end
    if evidence.soilIds == nil then return nil, "evidence needs the valid soil" end
  end
  if evidence.soilIds ~= nil then
    local soil, soilWhy = checkIdSet(evidence.soilIds, "evidence soilIds")
    if not soil then return nil, soilWhy end
    if next(soil) == nil then return nil, "evidence soilIds must name at least one soil" end
    profile.soilIds = soil
  end
  profile.tool = evidence.tool
  profile.drops = drops
  profile.evidence = { id = evidence.id, versions = { cct = versions.cct, ap = versions.ap }, nativeIsolation = true,
    placement = evidence.placement == true or nil, geometry = evidence.geometry == true or nil }
  return profile
end

-- A fresh Profile for key (callers may keep it), bound to evidence when given.
-- nil, reason for an unknown or follow-up key or bad evidence.
function M.get(key, evidence)
  if type(key) ~= "string" then return nil, "crop must be a name" end
  if FOLLOW_UP[key] then return nil, key .. " is a follow-up crop and not supported yet" end
  local record = TABLE[key]
  if not record then return nil, "unknown crop name" end
  local family = FAMILY[record.family]
  local profile = copy(record)
  profile.key = key
  profile.sitePitch, profile.rowPitch, profile.maxDigs = family.sitePitch, family.rowPitch, family.maxDigs
  profile.layers = family.layers and copy(family.layers) or nil
  profile.soilIds = copy(family.soilIds)
  if evidence ~= nil then return bind(profile, evidence) end
  return profile
end

return M
