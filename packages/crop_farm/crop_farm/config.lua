-- crop_farm.config: /crop_farm.cfg, a textutils.unserialize table written by setup. validate is
-- strict: unknown keys, wrong types, non-integers and out-of-range values are refused with
-- "<key>: <why>" and never clamped. Item names in messages go through ui_lib.text.prettyName.
-- Config = { crop, dock, length, rows, pollSeconds, seedKeep, collector, fuelItems, fuelMargin,
-- corePickup, coreBoneMeal, netStatus }; dock = { x, y, z, f, markerId } (F3 world coordinates).
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local state = require("turtle_lib.state")
local text = require("ui_lib.text")
local profiles = require("crop_farm.profiles")

local copy, isInt = util.copy, util.isInt

local M = {}

M.PATH = "/crop_farm.cfg"
M.FUEL_SLOT = 16
-- The most one turtle.suck call may ask for: seed.log (2026-12-11) asked 100 and got "Item count 100 out of range", a throw.
M.SUCK_MAX = 64
M.LIMITS = {
  maxLength = 16, maxRows = 8, maxVisits = 64,
  minPoll = 30,
}
-- The only items burned as fuel (unverified in the pack until probed).
M.FUEL_IDS = { ["minecraft:coal"] = true, ["minecraft:charcoal"] = true }
M.COLLECTORS = { none = true, catch = true, seed_only = true }

local POISON = "minecraft:poisonous_potato"

local function defaults()
  return {
    length = 8, rows = 1, pollSeconds = 120, seedKeep = 8, collector = "none",
    fuelItems = { "minecraft:coal", "minecraft:charcoal" }, fuelMargin = 8,
    corePickup = false, coreBoneMeal = false, netStatus = true,
  }
end

local KNOWN = { crop = true, dock = true }
for key in pairs(defaults()) do KNOWN[key] = true end

-- Whole numbers within [lo, hi], never beyond profiles.SAFE_INT (see there: persistence safety).
local function inRange(v, lo, hi)
  return profiles.safeInt(v) and v >= lo and v <= (hi or profiles.SAFE_INT)
end

-- A user-supplied key for a message: namespaced ids go through prettyName, never raw.
local function shown(value)
  if type(value) == "string" and string.find(value, ":", 1, true) then return text.prettyName(value) end
  return tostring(value)
end

local function checkDock(dock)
  if type(dock) ~= "table" then return "dock: required (x, y, z, f, markerId from F3)" end
  for key in pairs(dock) do
    if key ~= "x" and key ~= "y" and key ~= "z" and key ~= "f" and key ~= "markerId" then
      return "dock: unknown key " .. shown(key)
    end
  end
  if not pose.validPose(dock) or not profiles.safeInt(dock.x) or not profiles.safeInt(dock.y)
    or not profiles.safeInt(dock.z) then
    return "dock: x, y, z must be whole numbers within " .. profiles.SAFE_INT .. " and f 0 to 3"
  end
  if not profiles.validId(dock.markerId) then return "dock: markerId must be a block id" end
end

-- An array of ids: keys exactly 1..n, no duplicates.
local function checkIdList(list)
  if not profiles.isList(list) then return "must be a list of item ids" end
  local seen = {}
  for _, id in ipairs(list) do
    if not profiles.validId(id) then return "must be a list of item ids" end
    if seen[id] then return text.prettyName(id) .. " is listed twice" end
    seen[id] = true
  end
end

local function checkFuel(list, profile)
  local why = checkIdList(list)
  if why then return why end
  for _, id in ipairs(list) do
    if profile.outputIds[id] or id == profile.seedId or id == POISON then
      return text.prettyName(id) .. " is a product or planting item, not fuel"
    end
    if not M.FUEL_IDS[id] then return text.prettyName(id) .. " is not a qualified fuel" end
  end
end

-- Seed stock must fit one verified stack. The ceiling is known only once evidence is bound, so
-- validate checks it when the profile has one; a departure calls this and needs it.
function M.checkSeedCeiling(cfg, profile)
  if type(cfg) ~= "table" or type(profile) ~= "table" then return nil, "seedKeep: no config or profile" end
  if profile.family ~= "age" then return true end
  if not isInt(profile.seedStack) then return nil, "seedKeep: the seed stack limit is not verified yet" end
  if not isInt(cfg.seedKeep) or cfg.seedKeep > profile.seedStack then
    return nil, "seedKeep: more than one verified stack (" .. profile.seedStack .. ")"
  end
  return true
end

-- Config from raw (a table, as read from the file) for profile, or nil, "<key>: <why>".
function M.validate(raw, profile)
  if type(raw) ~= "table" then return nil, "config: must be a table" end
  if type(profile) ~= "table" or type(profile.key) ~= "string" then return nil, "crop: no profile" end
  local unknown = {}
  for key in pairs(raw) do
    if type(key) ~= "string" or not KNOWN[key] then unknown[#unknown + 1] = shown(key) end
  end
  if #unknown > 0 then
    table.sort(unknown)
    return nil, unknown[1] .. ": unknown key"
  end
  if raw.crop == nil then return nil, "crop: required" end
  if raw.crop ~= profile.key then return nil, "crop: does not match the profile" end
  local why = checkDock(raw.dock)
  if why then return nil, why end

  local cfg = defaults()
  for key in pairs(cfg) do
    if raw[key] ~= nil then cfg[key] = copy(raw[key]) end
  end
  cfg.crop, cfg.dock = profile.key, copy(raw.dock)
  local limits = M.LIMITS

  if not inRange(cfg.length, 1, limits.maxLength) then return nil, "length: whole number, 1 to " .. limits.maxLength end
  if not inRange(cfg.rows, 1, limits.maxRows) then return nil, "rows: whole number, 1 to " .. limits.maxRows end
  if cfg.length * cfg.rows > limits.maxVisits then
    return nil, "rows: length times rows is at most " .. limits.maxVisits .. " visits"
  end
  if not inRange(cfg.pollSeconds, limits.minPoll) then
    return nil, "pollSeconds: whole number, " .. limits.minPoll .. " to " .. profiles.SAFE_INT
  end
  if profile.family == "age" then
    if not inRange(cfg.seedKeep, 1) then return nil, "seedKeep: whole number, 1 to " .. profiles.SAFE_INT end
    if isInt(profile.seedStack) then
      local ok, ceiling = M.checkSeedCeiling(cfg, profile)
      if not ok then return nil, ceiling end
    end
  else
    cfg.seedKeep = 0
  end
  if type(cfg.collector) ~= "string" or not M.COLLECTORS[cfg.collector] then
    return nil, 'collector: "none", "catch" or "seed_only"'
  end
  if cfg.collector == "seed_only" and not profile.seedId then
    return nil, "collector: seed_only needs a crop that replants"
  end
  why = checkFuel(cfg.fuelItems, profile)
  if why then return nil, "fuelItems: " .. why end
  if not inRange(cfg.fuelMargin, 0) then return nil, "fuelMargin: whole number, 0 to " .. profiles.SAFE_INT end
  if cfg.corePickup == "filtered" then
    return nil, 'corePickup: "filtered" is reserved until verified; use false or "all"'
  end
  if cfg.corePickup ~= false and cfg.corePickup ~= "all" then return nil, 'corePickup: false or "all"' end
  if type(cfg.coreBoneMeal) ~= "boolean" then return nil, "coreBoneMeal: true or false" end
  if type(cfg.netStatus) ~= "boolean" then return nil, "netStatus: true or false" end
  return cfg
end

-- Reads and validates the file. profileFor(key) -> Profile | nil, reason defaults to profiles.get.
-- A missing, unreadable or malformed file is reported apart; nothing is guessed or defaulted.
function M.load(path, profileFor)
  path = path or M.PATH
  local raw, reason = state.readCandidate(path)
  if not raw and reason == "missing" then
    -- A save interrupted between its delete and move leaves only the temp file: that is a
    -- configured turtle, not first setup.
    local temp, tempReason = state.readCandidate(path .. ".tmp")
    if tempReason == "unreadable" then return nil, "config: cannot read " .. path .. ".tmp" end
    if tempReason == "invalid" then return nil, "config: " .. path .. ".tmp is not a valid table" end
    if temp then raw = temp end
  end
  if not raw then
    if reason == "missing" then return nil, "config: " .. path .. " is missing; run crop_farm setup" end
    if reason == "unreadable" then return nil, "config: cannot read " .. path end
    return nil, "config: " .. path .. " is not a valid table"
  end
  if type(raw.crop) ~= "string" then return nil, "crop: required" end
  local profile, why = (profileFor or profiles.get)(raw.crop)
  if not profile then return nil, "crop: " .. tostring(why or "no profile") end
  return M.validate(raw, profile)
end

-- Writes the validated, normalized config atomically; refuses one that does not validate.
function M.save(path, cfg)
  if type(cfg) ~= "table" then return false, "config: must be a table" end
  local profile, why = profiles.get(cfg.crop)
  if not profile then return false, "crop: " .. tostring(why) end
  local valid, reason = M.validate(cfg, profile)
  if not valid then return false, reason end
  return state.save(path or M.PATH, valid)
end

M.defaults = defaults

return M
