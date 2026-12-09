-- Craft planner for the storage terminal's turtle crafter (cc_storage_terminal mod).
-- Use it with: local planner = require("storage_crafter.craft_planner")
-- It turns a craft request into ordered craft steps against current stock, or says what is missing.
-- A book is { recipes = { [outputKey] = record } } with
--   record = { output = { key, name, count, maxCount }, grid = { [cell 1..9] = ingredientKey }, byproducts = {...} }
-- freeStock(key) -> integer is the stock minus other jobs' reservations.
-- plan = { key, amount, steps = { { key, crafts, record }, ... }, reserve = { [key] = n } }, dependencies first.
-- failure = { reason = "norecipe", key } | { reason = "amount" } | { reason = "missing", missing = { { key, count }, ... } }
--         | { reason = "loop", key } | { reason = "depth" }
local recipes = require("storage_crafter.recipes")
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.MAX_DEPTH = 8
M.MAX_AMOUNT = 1000000 -- the terminal prompt maximum

local function sortedKeys(t)
  local keys = {}
  for key in pairs(t) do keys[#keys + 1] = key end
  table.sort(keys)
  return keys
end

local provide

local function craft(state, key, crafts, depth)
  if depth > M.MAX_DEPTH then
    state.failure = { reason = "depth" }
    return
  end
  local record = recipes.get(state.book, key)
  state.path[key] = true
  local counts = recipes.ingredients(record)
  for _, ingredient in ipairs(sortedKeys(counts)) do
    provide(state, ingredient, counts[ingredient] * crafts, depth)
    if state.failure then return end
  end
  state.path[key] = nil
  state.steps[#state.steps + 1] = { key = key, crafts = crafts, record = record }
  state.surplus[key] = (state.surplus[key] or 0) + crafts * record.output.count
end

-- Covers `need` of `key` from surplus, free stock, then crafting; records what cannot be had.
provide = function(state, key, need, depth)
  local fromSurplus = math.min(need, state.surplus[key] or 0)
  if fromSurplus > 0 then
    state.surplus[key] = state.surplus[key] - fromSurplus
    need = need - fromSurplus
  end
  if need > 0 then
    local free = math.max(0, state.freeStock(key) - (state.reserve[key] or 0))
    local taken = math.min(need, free)
    if taken > 0 then
      state.reserve[key] = (state.reserve[key] or 0) + taken
      need = need - taken
    end
  end
  if need <= 0 then return end
  local record = recipes.get(state.book, key)
  if not record then
    state.missing[key] = (state.missing[key] or 0) + need
    return
  end
  if state.path[key] then
    state.failure = { reason = "loop", key = key }
    return
  end
  local count = record.output.count
  local crafts = math.ceil(need / count)
  craft(state, key, crafts, depth + 1)
  if state.failure then return end
  state.surplus[key] = state.surplus[key] - need
end

function M.plan(book, freeStock, key, amount)
  if type(amount) ~= "number" or amount < 1 or amount ~= math.floor(amount) or amount > M.MAX_AMOUNT then
    return nil, { reason = "amount" }
  end
  local record = recipes.get(book, key)
  if not record then return nil, { reason = "norecipe", key = key } end
  local state = { book = book, freeStock = freeStock, path = {}, surplus = {}, reserve = {}, missing = {}, steps = {} }
  craft(state, key, math.ceil(amount / record.output.count), 1)
  if state.failure then return nil, state.failure end
  if next(state.missing) then
    local list = {}
    for _, missingKey in ipairs(sortedKeys(state.missing)) do
      list[#list + 1] = { key = missingKey, count = state.missing[missingKey] }
    end
    return nil, { reason = "missing", missing = list }
  end
  return { key = key, amount = amount, steps = state.steps, reserve = state.reserve }
end

-- Largest multiple of the output count, up to cap, that plan accepts (0 if none).
function M.maxCraftable(book, freeStock, key, cap)
  local record = recipes.get(book, key)
  if not record then return 0 end
  local count = record.output.count
  local low, high = 0, math.floor(cap / count)
  while low < high do
    local mid = math.ceil((low + high) / 2)
    if M.plan(book, freeStock, key, mid * count) then low = mid else high = mid - 1 end
  end
  return low * count
end

local shortName = storage.prettyName -- "Oak Planks", the name players read

function M.describe(failure)
  if failure.reason == "missing" then
    local parts = {}
    for _, entry in ipairs(failure.missing) do
      parts[#parts + 1] = entry.count .. " " .. shortName(entry.key)
    end
    return "Missing: " .. table.concat(parts, ", ")
  elseif failure.reason == "loop" then
    return "Recipe loop at " .. failure.key
  elseif failure.reason == "amount" then
    return "Amount must be at least 1"
  elseif failure.reason == "depth" then
    return "Recipe chain too deep"
  end
  return "No recipe for " .. tostring(failure.key)
end

return M
