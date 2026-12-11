-- ranch.species: the four supported species and the items they use, pinned (Ranch Task 1).
-- Species = { key, animalId, feedId, product, supplyId?, cargoIds }. product is what the module
-- can collect from this species ("off" when it only breeds); supplyId is the tool or container the
-- turtle must carry for it. Only a fixture's qualified output subset and bounds authorize production.
local M = {}

local WOOL_COLORS = { "white", "orange", "magenta", "light_blue", "yellow", "lime", "pink", "gray",
  "light_gray", "cyan", "purple", "blue", "brown", "green", "red", "black" }

local ORDER = { "cow", "sheep", "chicken", "pig" }

local function wool()
  local ids = {}
  for i, color in ipairs(WOOL_COLORS) do ids[i] = "minecraft:" .. color .. "_wool" end
  return ids
end

local BUILD = {
  cow = function()
    return { key = "cow", animalId = "minecraft:cow", feedId = "minecraft:wheat", product = "milk",
      supplyId = "minecraft:bucket", cargoIds = { "minecraft:milk_bucket" } }
  end,
  sheep = function()
    return { key = "sheep", animalId = "minecraft:sheep", feedId = "minecraft:wheat", product = "wool",
      supplyId = "minecraft:shears", cargoIds = wool() }
  end,
  chicken = function()
    return { key = "chicken", animalId = "minecraft:chicken", feedId = "minecraft:wheat_seeds", product = "eggs",
      cargoIds = { "minecraft:egg" } }
  end,
  pig = function()
    return { key = "pig", animalId = "minecraft:pig", feedId = "minecraft:carrot", product = "off", cargoIds = {} }
  end,
}

-- The species for key, a fresh copy each call; nil for an unknown key.
function M.get(key)
  if type(key) ~= "string" then return nil end
  local build = BUILD[key]
  return build and build() or nil
end

function M.keys()
  local out = {}
  for i, key in ipairs(ORDER) do out[i] = key end
  return out
end

return M
