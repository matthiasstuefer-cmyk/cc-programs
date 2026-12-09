-- Recipe book for the storage crafter (cc_storage_terminal mod): the recipes players teach.
-- Use it with: local recipes = require("storage_crafter.recipes")
-- A book is a plain table: { version = 1, recipes = { [outputKey] = record }, readOnly = boolean }
-- A record is:
--   { output = { key, name, nbt?, count, maxCount }, grid = { [cell 1..9] = key },
--     byproducts = { key... }, taughtBy, taughtAt, recipeId? }
-- Keys are opaque strings here (item id, optionally "@" plus an nbt hash); only their type and length are checked.
-- A file that cannot be read safely (garbage, or a newer version) gives an empty read-only book, so
-- saving can never overwrite recipes this code does not understand.
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.PATH = "/.storage_crafter_recipes.dat"
M.VERSION = 1
M.GRID_SLOTS = { 1, 2, 3, 5, 6, 7, 9, 10, 11 } -- turtle slot of each 3x3 crafting cell
M.MAX_KEY = 128
M.READ_ONLY_ERROR = "recipe file is read-only (unknown version or unreadable)"

local function isInteger(value, low, high)
  return type(value) == "number" and value == math.floor(value) and value >= low and value <= high
end

local function newBook(readOnly)
  return { version = M.VERSION, recipes = {}, readOnly = readOnly == true }
end

-- Checks a record stored under `key`. Fills in output.maxCount (64) when it is absent.
function M.validRecord(key, record)
  if type(key) ~= "string" or key == "" or #key > M.MAX_KEY then
    return false, "bad key"
  end
  if type(record) ~= "table" then
    return false, "record is not a table"
  end
  local output = record.output
  if type(output) ~= "table" then
    return false, "missing output"
  end
  if output.key ~= key then
    return false, "output.key does not match the key"
  end
  if type(output.name) ~= "string" then
    return false, "output.name must be a string"
  end
  if not isInteger(output.count, 1, 64) then
    return false, "output.count must be an integer 1..64"
  end
  if output.maxCount == nil then
    output.maxCount = 64
  elseif not isInteger(output.maxCount, 1, 64) then
    return false, "output.maxCount must be an integer 1..64"
  end
  if type(record.grid) ~= "table" then
    return false, "missing grid"
  end
  local cells = 0
  for cell, ingredient in pairs(record.grid) do
    if not isInteger(cell, 1, 9) then
      return false, "grid cell must be an integer 1..9"
    end
    if type(ingredient) ~= "string" or ingredient == "" or #ingredient > M.MAX_KEY then
      return false, "grid cell " .. tostring(cell) .. " needs a key of 1.." .. M.MAX_KEY .. " characters"
    end
    cells = cells + 1
  end
  if cells == 0 then
    return false, "grid is empty"
  end
  if type(record.byproducts) ~= "table" then
    return false, "byproducts must be an array"
  end
  local count = 0
  for index, byproduct in pairs(record.byproducts) do
    if not isInteger(index, 1, math.huge) or type(byproduct) ~= "string" then
      return false, "byproducts must be an array of strings"
    end
    count = count + 1
  end
  if count ~= #record.byproducts then
    return false, "byproducts must be an array of strings"
  end
  if type(record.taughtBy) ~= "string" then
    return false, "taughtBy must be a string"
  end
  if type(record.taughtAt) ~= "number" then
    return false, "taughtAt must be a number"
  end
  if record.recipeId ~= nil and type(record.recipeId) ~= "string" then
    return false, "recipeId must be a string"
  end
  return true
end

-- Returns book, warnings. Never raises on bad file content.
function M.load(path)
  path = path or M.PATH
  local warnings = {}
  if not fs.exists(path) then
    local recovered
    for _, suffix in ipairs({ ".bak", ".tmp" }) do
      if fs.exists(path .. suffix) then
        recovered = path .. suffix
        break
      end
    end
    if not recovered then
      return newBook(false), warnings
    end
    warnings[#warnings + 1] = "recovered recipes from " .. recovered
    path = recovered
  end
  local text
  local handle = fs.open(path, "r")
  if handle then
    text = handle.readAll()
    handle.close()
  end
  local ok, data = false, nil
  if text then
    ok, data = pcall(textutils.unserialize, text)
  end
  if not ok or type(data) ~= "table" then
    warnings[#warnings + 1] = "recipe file is unreadable: " .. path
    return newBook(true), warnings
  end
  if data.version ~= M.VERSION or type(data.recipes) ~= "table" then
    warnings[#warnings + 1] = "recipe file has unknown version " .. tostring(data.version) .. ": " .. path
    return newBook(true), warnings
  end
  local book = newBook(false)
  local keys = {}
  for key in pairs(data.recipes) do
    keys[#keys + 1] = tostring(key)
  end
  table.sort(keys)
  for _, name in ipairs(keys) do
    local key = name
    local record = data.recipes[key]
    local valid, err = M.validRecord(key, record)
    if valid then
      book.recipes[key] = record
    else
      warnings[#warnings + 1] = "skipped recipe " .. name .. ": " .. tostring(err)
    end
  end
  return book, warnings
end

function M.save(book, path)
  if book.readOnly then
    return false, M.READ_ONLY_ERROR
  end
  path = path or M.PATH
  local tmp = path .. ".tmp"
  local bak = path .. ".bak"
  local text = textutils.serialize({ version = M.VERSION, recipes = book.recipes })
  local handle, reason = fs.open(tmp, "w")
  if not handle then
    return false, "cannot write " .. path .. ": " .. tostring(reason)
  end
  handle.write(text)
  handle.close()
  local check = fs.open(tmp, "r")
  local written = check and check.readAll()
  if check then
    check.close()
  end
  if written ~= text then
    pcall(fs.delete, tmp)
    return false, "cannot write " .. path .. ": verify failed"
  end
  local ok, err = pcall(function()
    if fs.exists(path) then
      if fs.exists(bak) then
        fs.delete(bak)
      end
      fs.move(path, bak)
    end
    fs.move(tmp, path)
  end)
  if not ok then
    -- Put the old file back if it was moved aside; the tmp copy stays as a recovery source.
    pcall(function()
      if not fs.exists(path) and fs.exists(bak) then
        fs.move(bak, path)
      end
    end)
    return false, "cannot write " .. path .. ": " .. tostring(err)
  end
  pcall(fs.delete, bak)
  return true
end

-- Finds the record stored under `key`. A plain-stack key ("name@") with no record of its own finds
-- the recipe of the plain output (stored under the bare id); variant keys never fall back.
function M.get(book, key)
  local record = book.recipes[key]
  if record == nil and type(key) == "string" then
    local name, nbt = storage.parseKey(key)
    if nbt == "" then
      return book.recipes[name]
    end
  end
  return record
end

-- Stores the record under its output key, replacing any earlier one.
function M.put(book, record)
  book.recipes[record.output.key] = record
end

-- Stores the record and saves the book; when saving fails the book is put back as it was. Returns true,
-- or false and the reason.
function M.store(book, record)
  local prior = M.get(book, record.output.key)
  M.put(book, record)
  local saved, err = M.save(book)
  if not saved then
    if prior then
      M.put(book, prior)
    else
      M.remove(book, record.output.key)
    end
    return false, err
  end
  return true
end

function M.remove(book, key)
  if book.recipes[key] == nil then
    return false
  end
  book.recipes[key] = nil
  return true
end

-- The plain key `name` wins; otherwise exactly one record whose output.name is `name`.
function M.findByOutputName(book, name)
  if book.recipes[name] then
    return book.recipes[name]
  end
  local found
  for _, record in pairs(book.recipes) do
    if record.output.name == name then
      if found then
        return nil, "ambiguous"
      end
      found = record
    end
  end
  if found then
    return found
  end
  return nil, "none"
end

-- Items consumed per craft: { [key] = number of grid cells holding it }.
function M.ingredients(record)
  local sums = {}
  for _, key in pairs(record.grid) do
    sums[key] = (sums[key] or 0) + 1
  end
  return sums
end

function M.cellSlot(cell)
  return M.GRID_SLOTS[cell]
end

-- What a craft left in the 3x3 cells (a reply's slots): the item ids, cell by cell.
function M.byproductsOf(slots)
  local list = {}
  for cell = 1, 9 do
    local item = slots[M.cellSlot(cell)]
    if item then list[#list + 1] = item.name end
  end
  return list
end

return M
