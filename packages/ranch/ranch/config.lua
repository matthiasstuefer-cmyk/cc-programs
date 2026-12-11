-- ranch.config: /ranch.cfg, a textutils.unserialize table written by setup. validate is strict:
-- unknown keys, wrong types, non-integers and out-of-range values are refused with "<key>: <why>"
-- and never clamped; the fixture's evidence is checked against the normalized setup.
-- Config = { species, fixture, dock, stations, products, keepAdults, populationCap, breedSeconds,
-- productSeconds, feedInput, collector, fuelMargin, shear, coreCensus, corePickup, cull }.
-- dock = { x, y, z, f } (F3 world coordinates; the markers belong to the fixture). `fixture` is the
-- key of the FixtureEvidence the setup was made against; fixtureFor(key) -> FixtureEvidence | nil.
-- Item and block names in messages go through ui_lib.text.prettyName.
--
-- FixtureEvidence shapes this module reads (plan line 42 lists the contract names; the fingerprint
-- needs the marker, face-revision and endpoint data too, so the fixture supplies them):
--   key, species, revision (>= 1), faceRevision (>= 1, the fence/work-face evidence revision),
--   capacity (>= 1), source = { minecraft, pack, loader, cc, ap?, record } (non-empty strings),
--   markers = { dock = id, [1] = id?, [2] = id? } (block ids; one per post the layout uses),
--   endpoints = { delivery = id, feed = id?, collector = id? } (block ids; feed when feedInput,
--   collector when collector = "right"), moveFuel (boolean), allows/isAir/observeMarker/
--   recoverMarker/verifyFace/verifyEndpoint (functions).
--   Per enabled path: a product other than "off" needs productJobs, productCargo, productFits,
--   productDelta (functions; safeAfterFeed optional, a function when present); coreCensus needs
--   censusPlan (function); corePickup needs pickupSlot and settlePickup (functions); a pig module
--   needs pigBreeding == true.
-- Callable signatures of allows/isAir/observeMarker/recoverMarker/verifyFace are pinned in the header of
-- ranch.nav (Task 2); the rest are pinned by the tasks that call them.
-- Integers are bounded only by SAFE (1e13), what textutils.serialize writes and reads back losslessly.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local state = require("turtle_lib.state")
local text = require("ui_lib.text")
local species = require("ranch.species")

local copy, isInt = util.copy, util.isInt

local M = {}

M.PATH = "/ranch.cfg"
M.SAFE = 10000000000000
M.LIMITS = {
  maxStations = 2,
  minBreedSeconds = 300, minProductSeconds = 60,
}
M.PRODUCTS = { milk = true, wool = true, eggs = true, off = true }
M.COLLECTORS = { delivery = true, right = true, none = true }

local KNOWN = {
  species = true, fixture = true, dock = true, stations = true, products = true, keepAdults = true,
  populationCap = true, breedSeconds = true, productSeconds = true, feedInput = true, collector = true,
  fuelMargin = true, shear = true, coreCensus = true, corePickup = true, cull = true,
}

local function inRange(v, lo, hi)
  return isInt(v) and v >= lo and v <= (hi or M.SAFE) and v <= M.SAFE and v >= -M.SAFE
end

local function validId(id)
  return type(id) == "string" and #id <= 100 and string.find(id, "^[a-z0-9_.-]+:[a-z0-9_./-]+$") ~= nil
end
M.validId = validId

local function checkDock(dock)
  if type(dock) ~= "table" then return "dock: required (x, y, z, f from F3)" end
  for key in pairs(dock) do
    if key ~= "x" and key ~= "y" and key ~= "z" and key ~= "f" then
      return "dock: unknown key " .. tostring(key)
    end
  end
  if not pose.validPose(dock) or not inRange(dock.x, -M.SAFE) or not inRange(dock.y, -M.SAFE)
    or not inRange(dock.z, -M.SAFE) then
    return "dock: x, y, z must be whole numbers and f 0 to 3"
  end
end

-- Posts by product: passive eggs need none, an active product one, a breeding pair two. A chicken
-- module with eggs and no pair stays at the dock; every other module needs a post.
local function defaultStations(products)
  if products == "eggs" then return 0 end
  if products == "off" then return 2 end
  return 1
end

local function layoutError(sp, cfg)
  local name = text.prettyName(sp.animalId)
  if type(cfg.products) ~= "string" or not M.PRODUCTS[cfg.products] then
    return 'products: "milk", "wool", "eggs" or "off"'
  end
  if cfg.products ~= "off" and cfg.products ~= sp.product then
    return "products: " .. name .. " cannot make " .. cfg.products
  end
  if not inRange(cfg.stations, 0, M.LIMITS.maxStations) then return "stations: whole number, 0 to " .. M.LIMITS.maxStations end
  if cfg.stations == 0 and cfg.products ~= "eggs" then
    return "stations: no post is only for passive eggs"
  end
  if cfg.stations == 1 and cfg.products ~= "milk" and cfg.products ~= "wool" then
    return "stations: one post needs an active product (milk or wool); a breeding pair needs two"
  end
end

-- Structure and ranges of a raw config; defaults filled from the species. Needs no fixture.
-- Returns the normalized config or nil, "<key>: <why>".
local function normalize(raw)
  if type(raw) ~= "table" then return nil, "config: must be a table" end
  local unknown = {}
  for key in pairs(raw) do
    if type(key) ~= "string" or not KNOWN[key] then unknown[#unknown + 1] = tostring(key) end
  end
  if #unknown > 0 then
    table.sort(unknown)
    return nil, unknown[1] .. ": unknown key"
  end
  if raw.species == nil then return nil, "species: required" end
  local sp = species.get(raw.species)
  if not sp then return nil, "species: cow, sheep, chicken or pig" end
  if type(raw.fixture) ~= "string" or raw.fixture == "" or #raw.fixture > 100 then
    return nil, "fixture: required, the key of the fixture the module was built to"
  end
  local why = checkDock(raw.dock)
  if why then return nil, why end

  local cfg = {}
  for key in pairs(KNOWN) do
    if raw[key] ~= nil then cfg[key] = copy(raw[key]) end
  end
  cfg.species, cfg.fixture = sp.key, raw.fixture
  -- + 0 turns a signed zero into 0, so equal docks encode (and fingerprint) alike
  cfg.dock = { x = raw.dock.x + 0, y = raw.dock.y + 0, z = raw.dock.z + 0, f = raw.dock.f + 0 }
  if cfg.products == nil then cfg.products = sp.product end
  if cfg.stations == nil and type(cfg.products) == "string" then cfg.stations = defaultStations(cfg.products) end
  why = layoutError(sp, cfg)
  if why then return nil, why end

  if cfg.shear == nil then cfg.shear = (cfg.products == "wool") and "native" or "off" end
  if cfg.shear ~= "native" and cfg.shear ~= "off" then
    return nil, 'shear: "native" or "off"; dispenser and core shearing are not part of v1'
  end
  if cfg.shear == "native" and cfg.products ~= "wool" then return nil, "shear: native shearing is for wool" end
  if cfg.shear == "off" and cfg.products == "wool" then return nil, "shear: wool needs native shearing" end

  if cfg.collector == nil then
    cfg.collector = (cfg.products == "wool" or cfg.products == "eggs") and "delivery" or "none"
  end
  if type(cfg.collector) ~= "string" or not M.COLLECTORS[cfg.collector] then
    return nil, 'collector: "delivery", "right" or "none"'
  end
  if cfg.collector ~= "none" and cfg.products ~= "wool" and cfg.products ~= "eggs" then
    return nil, "collector: only wool and eggs are collected passively"
  end
  if cfg.collector == "none" and cfg.products == "eggs" then
    return nil, 'collector: eggs need "delivery" or "right"'
  end

  local limits = M.LIMITS
  if cfg.feedInput == nil then cfg.feedInput = false end
  if type(cfg.feedInput) ~= "boolean" then return nil, "feedInput: true or false" end
  if cfg.keepAdults == nil then cfg.keepAdults = 2 end
  if cfg.populationCap == nil then cfg.populationCap = 4 end
  if cfg.breedSeconds == nil then cfg.breedSeconds = 330 end
  if cfg.productSeconds == nil then cfg.productSeconds = 300 end
  if cfg.fuelMargin == nil then cfg.fuelMargin = 8 end
  if cfg.coreCensus == nil then cfg.coreCensus = false end
  if cfg.corePickup == nil then cfg.corePickup = false end
  if cfg.cull == nil then cfg.cull = "off" end

  if not inRange(cfg.populationCap, 1) then return nil, "populationCap: whole number, 1 or more" end
  local minKeep = cfg.stations == 2 and 2 or 1
  if not inRange(cfg.keepAdults, minKeep, cfg.populationCap) then
    return nil, "keepAdults: whole number, " .. minKeep .. " to populationCap (" .. cfg.populationCap .. ")"
  end
  if not inRange(cfg.breedSeconds, limits.minBreedSeconds) then
    return nil, "breedSeconds: whole number, " .. limits.minBreedSeconds .. " or more"
  end
  if not inRange(cfg.productSeconds, limits.minProductSeconds) then
    return nil, "productSeconds: whole number, " .. limits.minProductSeconds .. " or more"
  end
  if not inRange(cfg.fuelMargin, 0) then return nil, "fuelMargin: whole number, 0 or more" end
  if type(cfg.coreCensus) ~= "boolean" then return nil, "coreCensus: true or false" end
  if type(cfg.corePickup) ~= "boolean" then return nil, "corePickup: true or false" end
  if cfg.cull ~= "off" then return nil, 'cull: "off"; automatic culling is not part of v1' end
  return cfg
end

local FUNCTIONS = { "allows", "isAir", "observeMarker", "recoverMarker", "verifyFace", "verifyEndpoint" }
local SOURCE_TEXT = { "minecraft", "pack", "loader", "cc", "record" }

-- FixtureEvidence structure: true, or nil, what is missing or unsupported (without the "fixture:" prefix).
function M.checkFixture(fixture)
  if type(fixture) ~= "table" then return nil, "not a table" end
  if type(fixture.key) ~= "string" or fixture.key == "" then return nil, "key" end
  if not species.get(fixture.species) then return nil, "species" end
  if not inRange(fixture.revision, 1) then return nil, "revision" end
  if not inRange(fixture.faceRevision, 1) then return nil, "faceRevision" end
  if not inRange(fixture.capacity, 1) then return nil, "capacity" end
  if type(fixture.moveFuel) ~= "boolean" then return nil, "moveFuel" end
  local source = fixture.source
  if type(source) ~= "table" then return nil, "source" end
  for _, field in ipairs(SOURCE_TEXT) do
    if type(source[field]) ~= "string" or source[field] == "" then return nil, "source." .. field end
  end
  if source.ap ~= nil and (type(source.ap) ~= "string" or source.ap == "") then return nil, "source.ap" end
  if type(fixture.markers) ~= "table" or not validId(fixture.markers.dock) then return nil, "markers.dock" end
  for i = 1, M.LIMITS.maxStations do
    if fixture.markers[i] ~= nil and not validId(fixture.markers[i]) then return nil, "markers[" .. i .. "]" end
  end
  local endpoints = fixture.endpoints
  if type(endpoints) ~= "table" or not validId(endpoints.delivery) then return nil, "endpoints.delivery" end
  for _, field in ipairs({ "feed", "collector" }) do
    if endpoints[field] ~= nil and not validId(endpoints[field]) then return nil, "endpoints." .. field end
  end
  for _, name in ipairs(FUNCTIONS) do
    if type(fixture[name]) ~= "function" then return nil, name end
  end
  return true
end

local PRODUCT_CALLBACKS = { "productJobs", "productCargo", "productFits", "productDelta" }

-- Callable evidence for each enabled path; true or nil, "<key>: <why>".
local function checkPaths(cfg, fixture)
  if cfg.products ~= "off" then
    for _, name in ipairs(PRODUCT_CALLBACKS) do
      if type(fixture[name]) ~= "function" then return nil, "fixture: no " .. name .. " evidence for " .. cfg.products end
    end
    if fixture.safeAfterFeed ~= nil and type(fixture.safeAfterFeed) ~= "function" then
      return nil, "fixture: safeAfterFeed evidence for " .. cfg.products .. " is not callable"
    end
  end
  if cfg.coreCensus and type(fixture.censusPlan) ~= "function" then return nil, "coreCensus: the fixture has no census plan" end
  if cfg.corePickup and (type(fixture.pickupSlot) ~= "function" or type(fixture.settlePickup) ~= "function") then
    return nil, "corePickup: the fixture has no pickup evidence"
  end
  return true
end

-- The fixture-dependent part of validate, for an already normalized cfg: true or nil, "<key>: <why>".
local function checkAgainstFixture(cfg, fixtureFor)
  if type(fixtureFor) ~= "function" then return nil, "fixture: no evidence source" end
  local called, fixture = pcall(fixtureFor, cfg.fixture)
  if not called then return nil, "fixture: evidence lookup failed" end
  if fixture == nil then return nil, "fixture: no evidence for " .. cfg.fixture end
  local ok, what = M.checkFixture(fixture)
  if not ok then return nil, "fixture: unsupported evidence (" .. what .. ")" end
  if fixture.key ~= cfg.fixture then return nil, "fixture: evidence is for " .. fixture.key .. ", not " .. cfg.fixture end
  if fixture.species ~= cfg.species then
    return nil, "fixture: " .. cfg.fixture .. " is for " .. fixture.species .. ", not " .. cfg.species
  end
  if cfg.populationCap > fixture.capacity then
    return nil, "populationCap: more than the fixture holds (" .. fixture.capacity .. ")"
  end
  for i = 1, cfg.stations do
    if fixture.markers[i] == nil then return nil, "fixture: no marker evidence for post " .. i end
  end
  if cfg.feedInput and fixture.endpoints.feed == nil then return nil, "feedInput: the fixture has no feed chest evidence" end
  if cfg.collector == "right" and fixture.endpoints.collector == nil then
    return nil, "collector: the fixture has no collector evidence"
  end
  local paths, pathWhy = checkPaths(cfg, fixture)
  if not paths then return nil, pathWhy end
  if cfg.species == "pig" and fixture.pigBreeding ~= true then return nil, "fixture: pig breeding is not qualified" end
  local asked, allowed, why = pcall(fixture.allows, copy(cfg))
  if not asked then return nil, "fixture: the allowed-setup check failed" end
  if allowed ~= true then
    return nil, "fixture: " .. (type(why) == "string" and why ~= "" and why or "does not allow this setup")
  end
  return true
end

-- The normalized config from raw without any fixture evidence (shape, ranges, species rules), or nil, why.
M.normalize = normalize

-- Config from raw (a table, as read from the file) against the evidence fixtureFor(key) returns,
-- or nil, "<key>: <why>".
function M.validate(raw, fixtureFor)
  local cfg, why = normalize(raw)
  if not cfg then return nil, why end
  local ok, reason = checkAgainstFixture(cfg, fixtureFor)
  if not ok then return nil, reason end
  return cfg
end

-- Reads and validates the file. A missing, unreadable or malformed file is reported apart; nothing
-- is guessed or defaulted.
function M.load(path, fixtureFor)
  path = path or M.PATH
  local raw, reason = state.readCandidate(path)
  if not raw then
    if reason == "missing" then return nil, "config: " .. path .. " is missing; run ranch to set up" end
    if reason == "unreadable" then return nil, "config: cannot read " .. path end
    return nil, "config: " .. path .. " is not a valid table"
  end
  return M.validate(raw, fixtureFor)
end

-- Writes the normalized config atomically; refuses one that does not validate against the evidence
-- fixtureFor returns, so a saved file always loads.
function M.save(path, cfg, fixtureFor)
  local valid, reason = M.validate(cfg, fixtureFor)
  if not valid then return false, reason end
  return state.save(path or M.PATH, valid)
end

return M
