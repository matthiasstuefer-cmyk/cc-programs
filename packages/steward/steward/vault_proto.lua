-- Version 1 of steward's vault rednet protocol. Validated packets contain only wire fields.
local M = {
  PROTOCOL = "steward.vault.v1", V = 1,
  MAX_ID = 64, MAX_QUERY = 256, MAX_KEY = 128, MAX_COUNT = 1024,
  MAX_ITEMS = 20, MAX_NAME = 64, MAX_REASON = 256, MAX_STATION_NAME = 24, MAX_STATIONS = 16,
  MAX_FILTER = 64, MAX_INGREDIENTS = 9, MAX_INVENTORIES = 24, MAX_SLOTS = 9,
  UNKNOWN_STATION = "No station named ",
  WAIT_TIMEOUT = 5,
}

local envelope = { v = true, kind = true, id = true }

local function boundedString(value, min, max)
  return type(value) == "string" and #value >= min and #value <= max and not value:find("[%z\1-\31\127]")
end

local function whole(value, min, max)
  return type(value) == "number" and value >= min and value <= max and value == math.floor(value)
end

local function hasOnly(value, common, extra)
  for field in pairs(value) do
    if not common[field] and not extra[field] then return false end
  end
  return true
end

local requestFields = {
  pair = {}, items = { query = true }, low = {}, craft = { key = true, count = true },
  deliver = { key = true, count = true, station = true },
  keep = { station = true, key = true, count = true },
  stations = {},
  recipe = { key = true, count = true }, inventories = { filter = true },
}

-- A station is named by its integer id or by its name (the vault compares names without case).
local function validStation(value)
  return M.isStationId(value) or M.isStationName(value)
end

-- Station names, ids and rows that fit the wire; the vault skips saved stations that do not.
function M.isStationName(value)
  return boundedString(value, 1, M.MAX_STATION_NAME)
end

function M.isStationId(value)
  return whole(value, 1, 2147483647)
end

function M.isKey(value)
  return boundedString(value, 1, M.MAX_KEY)
end

-- Returns a clean request, or nil, reason, id. Only v1 requests with a usable id can be refused by id.
function M.validateRequest(msg)
  if type(msg) ~= "table" or msg.v ~= M.V or not boundedString(msg.id, 1, M.MAX_ID) or msg.kind == "reply" then
    return nil, "Invalid request"
  end
  local fields = requestFields[msg.kind]
  if not fields or not hasOnly(msg, envelope, fields) then
    return nil, "Invalid request", msg.id
  end
  if msg.kind == "items" and msg.query ~= nil and not boundedString(msg.query, 0, M.MAX_QUERY) then
    return nil, "Invalid query", msg.id
  end
  if msg.kind == "craft" then
    if not M.isKey(msg.key) then return nil, "Invalid item key", msg.id end
    if not whole(msg.count, 1, M.MAX_COUNT) then
      return nil, "Count must be a whole number from 1 to " .. M.MAX_COUNT, msg.id
    end
  end
  if msg.kind == "deliver" or msg.kind == "keep" then
    if msg.station ~= nil and not validStation(msg.station) then return nil, "Invalid station", msg.id end
    if msg.kind == "keep" and msg.station == nil then return nil, "Invalid station", msg.id end
    if not M.isKey(msg.key) then return nil, "Invalid item key", msg.id end
    local min = msg.kind == "keep" and 0 or 1
    if not whole(msg.count, min, M.MAX_COUNT) then
      return nil, "Count must be a whole number from " .. min .. " to " .. M.MAX_COUNT, msg.id
    end
  end
  if msg.kind == "recipe" then
    if not M.isKey(msg.key) then return nil, "Invalid item key", msg.id end
    if msg.count ~= nil and not whole(msg.count, 1, M.MAX_COUNT) then
      return nil, "Count must be a whole number from 1 to " .. M.MAX_COUNT, msg.id
    end
  end
  if msg.kind == "inventories" and msg.filter ~= nil and not boundedString(msg.filter, 0, M.MAX_FILTER) then
    return nil, "Invalid filter", msg.id
  end
  return {
    v = M.V, kind = msg.kind, id = msg.id, query = msg.query, key = msg.key, count = msg.count,
    station = msg.station, filter = msg.filter,
  }
end

local replyFields = { ok = true, items = true, made = true, reason = true, queued = true, stations = true, known = true,
  recipe = true, inventories = true }
local stationRowFields = { id = true, name = true, imports = true }
local rowFields = { key = true, name = true, count = true, craftable = true, want = true }
local noFields = {}
local MAX_SAFE_INTEGER = 9007199254740991
local recipeFields = { output_count = true, ingredients = true, can_make = true, missing = true, capped = true }
local inventoryFields = { list = true, truncated = true }
local inventoryRowFields = { name = true, kind = true, slots = true, input = true, fuel = true, output = true }
local inventoryKinds = { station = true, furnace = true, inventory = true }
local slotFields = { name = true, count = true }

-- An array of at most `max` rows that passes `valid(row)`, copied through `copy`; nil when anything is off.
local function cleanArray(value, max, valid, copy)
  if type(value) ~= "table" then return nil end
  local out, count, last = {}, 0, 0
  for i, row in pairs(value) do
    if not whole(i, 1, max) or not valid(row) then return nil end
    out[i] = copy(row)
    count, last = count + 1, math.max(last, i)
  end
  if count ~= last then return nil end
  return out
end

local function validNamedCount(row, withKey)
  return type(row) == "table" and hasOnly(row, withKey and rowFields or slotFields, noFields)
    and (not withKey or M.isKey(row.key)) and boundedString(row.name, 1, M.MAX_NAME)
    and whole(row.count, 0, MAX_SAFE_INTEGER)
end

local function keyedRow(row) return { key = row.key, name = row.name, count = row.count } end
local function slotRow(row) return { name = row.name, count = row.count } end
local function validKeyed(row)
  return validNamedCount(row, true) and row.craftable == nil and row.want == nil
end
local function validSlot(row) return validNamedCount(row, false) end

local function cleanRecipe(value)
  if type(value) ~= "table" or not hasOnly(value, recipeFields, noFields)
    or not whole(value.output_count, 1, MAX_SAFE_INTEGER) or not whole(value.can_make, 0, MAX_SAFE_INTEGER) then
    return nil
  end
  local ingredients = cleanArray(value.ingredients, M.MAX_INGREDIENTS, validKeyed, keyedRow)
  local missing = cleanArray(value.missing, M.MAX_INGREDIENTS, validKeyed, keyedRow)
  if not ingredients or not missing then return nil end
  if value.capped ~= nil and value.capped ~= true then return nil end
  return { output_count = value.output_count, ingredients = ingredients, can_make = value.can_make, missing = missing,
    capped = value.capped }
end

local function cleanInventories(value)
  if type(value) ~= "table" or not hasOnly(value, inventoryFields, noFields) or type(value.truncated) ~= "boolean" then
    return nil
  end
  local function validRow(row)
    if type(row) ~= "table" or not hasOnly(row, inventoryRowFields, noFields)
      or not boundedString(row.name, 1, M.MAX_NAME) or not inventoryKinds[row.kind] then return false end
    if cleanArray(row.slots, M.MAX_SLOTS, validSlot, slotRow) == nil then return false end
    for _, field in ipairs({ "input", "fuel", "output" }) do
      if row[field] ~= nil and not validSlot(row[field]) then return false end
    end
    return true
  end
  local function copyRow(row)
    local out = { name = row.name, kind = row.kind, slots = cleanArray(row.slots, M.MAX_SLOTS, validSlot, slotRow) }
    for _, field in ipairs({ "input", "fuel", "output" }) do
      if row[field] ~= nil then out[field] = slotRow(row[field]) end
    end
    return out
  end
  local list = cleanArray(value.list, M.MAX_INVENTORIES, validRow, copyRow)
  if not list then return nil end
  return { list = list, truncated = value.truncated }
end

-- Returns a clean reply, or nil, reason. A recipe batch can make more than the requested count.
function M.validateReply(msg)
  if type(msg) ~= "table" or msg.v ~= M.V or msg.kind ~= "reply" or not boundedString(msg.id, 1, M.MAX_ID)
    or type(msg.ok) ~= "boolean" or not hasOnly(msg, envelope, replyFields)
    or (msg.made ~= nil and not whole(msg.made, 0, MAX_SAFE_INTEGER))
    or (msg.reason ~= nil and not boundedString(msg.reason, 0, M.MAX_REASON))
    or (msg.queued ~= nil and type(msg.queued) ~= "boolean") then
    return nil, "Invalid reply"
  end
  local out = {
    v = M.V, kind = "reply", id = msg.id, ok = msg.ok, made = msg.made, reason = msg.reason, queued = msg.queued,
  }
  if msg.known ~= nil then
    -- Only the refusal of an unknown station names the stations that do exist.
    if msg.ok or type(msg.reason) ~= "string" or #msg.reason <= #M.UNKNOWN_STATION
      or msg.reason:sub(1, #M.UNKNOWN_STATION) ~= M.UNKNOWN_STATION
      or type(msg.known) ~= "table" then return nil, "Invalid known" end
    out.known = {}
    local count, last = 0, 0
    for i, name in pairs(msg.known) do
      if not whole(i, 1, M.MAX_STATIONS) or not M.isStationName(name) then
        return nil, "Invalid known"
      end
      out.known[i] = name
      count, last = count + 1, math.max(last, i)
    end
    if count ~= last then return nil, "Invalid known" end
  end
  if msg.recipe ~= nil then
    out.recipe = cleanRecipe(msg.recipe)
    if not out.recipe then return nil, "Invalid recipe" end
  end
  if msg.inventories ~= nil then
    out.inventories = cleanInventories(msg.inventories)
    if not out.inventories then return nil, "Invalid inventories" end
  end
  if msg.stations ~= nil then
    if type(msg.stations) ~= "table" then return nil, "Invalid stations" end
    out.stations = {}
    local count, last = 0, 0
    for i, row in pairs(msg.stations) do
      if not whole(i, 1, M.MAX_STATIONS) or type(row) ~= "table" or not hasOnly(row, stationRowFields, noFields)
        or not M.isStationId(row.id) or not M.isStationName(row.name)
        or type(row.imports) ~= "boolean" then
        return nil, "Invalid stations"
      end
      out.stations[i] = { id = row.id, name = row.name, imports = row.imports }
      count, last = count + 1, math.max(last, i)
    end
    if count ~= last then return nil, "Invalid stations" end
  end
  if msg.items == nil then return out end
  if type(msg.items) ~= "table" then return nil, "Invalid items" end
  local items, count, last = {}, 0, 0
  for i, row in pairs(msg.items) do
    if not whole(i, 1, M.MAX_ITEMS) or type(row) ~= "table" or not hasOnly(row, rowFields, noFields)
      or not M.isKey(row.key) or not boundedString(row.name, 1, M.MAX_NAME)
      or not whole(row.count, 0, MAX_SAFE_INTEGER) or type(row.craftable) ~= "boolean"
      or (row.want ~= nil and not whole(row.want, 0, MAX_SAFE_INTEGER)) then
      return nil, "Invalid items"
    end
    items[i] = { key = row.key, name = row.name, count = row.count, craftable = row.craftable, want = row.want }
    count, last = count + 1, math.max(last, i)
  end
  if count ~= last then return nil, "Invalid items" end
  out.items = items
  return out
end

return M
