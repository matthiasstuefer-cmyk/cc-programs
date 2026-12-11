-- The stock keeper's saved targets: { version = 1, targets = { [plainKey] = amount } }.
-- A plain key is a plain stack key "id@" (no NBT). A file that is newer, or unreadable with no usable
-- backup, is opened read-only (a newer file's targets are shown) and is never overwritten. An unreadable
-- file with a usable .bak loads the backup (store.backup, store.mainBad; see save_file.read).
local storage = require("cc_storage_terminal.storage_index")
local saveFile = require("vault.save_file")

local M = {}

M.PATH = "/.storage_demo_stock.dat"
M.VERSION = 1
M.MAX_TARGETS = 64
M.MAX_AMOUNT = 1000000

local function newStore(path, readOnly, problem)
  return { path = path, targets = {}, readOnly = readOnly == true, problem = problem }
end

local function isPlainKey(key)
  if type(key) ~= "string" then
    return false
  end
  local name, variant = storage.parseKey(key)
  return name ~= "" and variant == ""
end

local function validAmount(amount)
  return type(amount) == "number" and amount == math.floor(amount) and amount >= 0 and amount <= M.MAX_AMOUNT
end

-- Returns a store. A missing file gives an empty writable store.
function M.load(path)
  path = path or M.PATH
  if not fs.exists(path) and not fs.exists(path .. ".bak") then
    return newStore(path)
  end
  local data, info = saveFile.read(path, function(text)
    local ok, value = pcall(textutils.unserialize, text)
    -- A newer file (version above VERSION) counts as usable whatever its shape: it is the newer read-only
    -- case, never passed over for an older backup.
    if ok and type(value) == "table" and (type(value.targets) == "table" or saveFile.isNewer(value, M.VERSION)) then
      return value
    end
    return nil
  end)
  if data == nil then
    return newStore(path, true, "file is unreadable: " .. (info and info.source or path))
  end
  local newer = data.version ~= M.VERSION
  local store = newStore(path, newer, newer and ("file has unknown version " .. tostring(data.version)) or nil)
  if info.backup then
    -- A garbled file (or a crash between save's moves) fell back to the backup; the next save replaces the
    -- garbled file and keeps the backup.
    store.backup = { when = info.when, source = info.source }
    store.mainBad = info.mainBad
  end
  local count = 0
  for key, amount in pairs(type(data.targets) == "table" and data.targets or {}) do
    if isPlainKey(key) and validAmount(amount) and amount > 0 and (newer or count < M.MAX_TARGETS) then
      store.targets[key] = amount
      count = count + 1
    end
  end
  return store
end

-- Sets the target of a plain key; amount 0 removes it. Saves the whole file on success. Returns
-- true, or false and a message; on failure the targets in memory stay as they were.
function M.set(store, key, amount)
  if store.readOnly then
    return false, "Cannot save targets: " .. tostring(store.problem)
  end
  if not isPlainKey(key) then
    return false, "Only plain items can be kept"
  end
  if not validAmount(amount) then
    return false, "Amount must be a whole number from 0 to " .. M.MAX_AMOUNT
  end
  local before = store.targets[key]
  if amount == 0 and before == nil then
    return true
  end
  if before == nil then
    local count = 0
    for _ in pairs(store.targets) do
      count = count + 1
    end
    if count >= M.MAX_TARGETS then
      return false, "At most " .. M.MAX_TARGETS .. " targets"
    end
  end
  store.targets[key] = amount > 0 and amount or nil
  local ok, err = saveFile.save(store.path, textutils.serialize({ version = M.VERSION, targets = store.targets }),
    { replaceBad = store.mainBad })
  if not ok then
    store.targets[key] = before
    return false, "Cannot save targets: " .. tostring(err)
  end
  store.mainBad = nil
  return true
end

function M.get(store, key)
  return store.targets[key]
end

-- The target keys in sorted order.
function M.keys(store)
  local list = {}
  for key in pairs(store.targets) do
    list[#list + 1] = key
  end
  table.sort(list)
  return list
end

return M
