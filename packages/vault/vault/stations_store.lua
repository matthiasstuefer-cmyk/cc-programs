-- The stations saved file: { version = 1, nextId, stations = { { id, name, peripheral, keep, import,
-- pushed, evacuating } } }. Keys are vault plain keys "id@". A file that is newer or unreadable is opened read-only
-- and never overwritten: a newer file keeps only each station's id, name and peripheral (so the chests
-- stay excluded from storage), an unreadable one knows nothing. The peripheral of every entry that is
-- skipped (invalid or duplicate name or id, over a cap) is kept in store.extraExcluded, so that chest
-- still stays out of storage.
local storage = require("cc_storage_terminal.storage_index")
local saveFile = require("vault.save_file")

local M = {}

M.PATH = "/.storage_demo_stations.dat"
M.VERSION = 1
M.MAX_STATIONS = 16
M.MAX_RULES = 32
M.MAX_NAME = 24
M.MAX_AMOUNT = 1000000
M.MAX_PERIPHERAL = 128
-- Longest item key a new rule may have: the station view's tile key "@stnkeep:<id>:<key>" must fit the
-- terminal's key limit (storage.MAX_KEY, 128) with room for a 9 digit id, so a rule is never invisible. Longer
-- keys already in a file stay (and the view counts them as hidden rules).
M.MAX_RULE_KEY = 100
M.KEY_TOO_LONG = "Item id too long"
M.MAX_EXTRA_EXCLUDED = 256

local function newStore(path, readOnly, problem, mode)
  return {
    path = path, stations = {}, extraExcluded = {}, nextId = 1, readOnly = readOnly == true, problem = problem, mode = mode or "ok",
  }
end

local function newStation(id, name, peripheral)
  return { id = id, name = name, peripheral = peripheral, keep = {}, import = { all = false, items = {} }, pushed = {}, evacuating = false }
end

function M.isPlainKey(key)
  if type(key) ~= "string" or #key > storage.MAX_KEY then
    return false
  end
  local name, variant = storage.parseKey(key)
  return name ~= "" and variant == ""
end

local function validAmount(amount)
  return type(amount) == "number" and amount == math.floor(amount) and amount >= 1 and amount <= M.MAX_AMOUNT
end

local function validPeripheral(peripheral)
  return type(peripheral) == "string" and peripheral ~= "" and #peripheral <= M.MAX_PERIPHERAL
end

local function validId(id)
  return type(id) == "number" and id == math.floor(id) and id >= 1
end

-- Remembers the peripheral of a skipped file entry (bounded; only valid names).
local function excludeSkipped(store, raw)
  if type(raw) == "table" and validPeripheral(raw.peripheral) then
    if #store.extraExcluded < M.MAX_EXTRA_EXCLUDED then
      store.extraExcluded[#store.extraExcluded + 1] = raw.peripheral
    else
      store.extraDropped = true
    end
  end
end

-- Says in store.problem that skipped entries beyond the cap could not be kept excluded.
local function noteDropped(store)
  if store.extraDropped then
    local text = "more than " .. M.MAX_EXTRA_EXCLUDED .. " skipped station chests: the extra ones count as storage"
    store.problem = store.problem and (store.problem .. "; " .. text) or text
  end
end

local function sortedKeys(tbl)
  local keys = {}
  for key in pairs(tbl) do
    if type(key) == "string" then
      keys[#keys + 1] = key
    end
  end
  table.sort(keys)
  return keys
end

local function count(tbl)
  local n = 0
  for _ in pairs(tbl) do
    n = n + 1
  end
  return n
end

local function trim(text)
  return (string.gsub(string.gsub(text, "^%s+", ""), "%s+$", ""))
end

-- Returns the trimmed name, or nil and a message. exceptId lets a station keep its own name.
function M.validName(store, name, exceptId)
  if type(name) ~= "string" then
    return nil, "Name must be text"
  end
  local trimmed = trim(name)
  if trimmed == "" or #trimmed > M.MAX_NAME then
    return nil, "Name must be 1 to " .. M.MAX_NAME .. " characters"
  end
  local lower = string.lower(trimmed)
  for _, station in ipairs(store.stations) do
    if station.id ~= exceptId and string.lower(station.name) == lower then
      return nil, "A station is already called " .. station.name
    end
  end
  return trimmed
end

function M.find(store, id)
  for _, station in ipairs(store.stations) do
    if station.id == id then
      return station
    end
  end
  return nil
end

-- Reads a version 1 station from file data; returns the station or nil. Adds to problems what it drops.
local function readStation(store, raw, problems)
  if type(raw) ~= "table" or not validId(raw.id)
    or M.find(store, raw.id) or not validPeripheral(raw.peripheral) then
    problems[#problems + 1] = "a station entry is invalid"
    return nil
  end
  local name = M.validName(store, raw.name)
  if not name then
    problems[#problems + 1] = "station " .. raw.id .. " has an invalid or duplicate name"
    return nil
  end
  local station = newStation(raw.id, name, raw.peripheral)
  local function readAmounts(source, target, label)
    if type(source) ~= "table" then
      return
    end
    for _, key in ipairs(sortedKeys(source)) do
      local amount = source[key]
      if M.isPlainKey(key) and validAmount(amount) then
        if count(target) < M.MAX_RULES then
          target[key] = amount
        else
          problems[#problems + 1] = "station " .. raw.id .. " has more than " .. M.MAX_RULES .. " " .. label
        end
      end
    end
  end
  station.evacuating = raw.evacuating == true
  readAmounts(raw.keep, station.keep, "keep rules")
  readAmounts(raw.pushed, station.pushed, "pushed kinds")
  if type(raw.import) == "table" then
    station.import.all = raw.import.all == true
    if type(raw.import.items) == "table" then
      for _, key in ipairs(sortedKeys(raw.import.items)) do
        local flag = raw.import.items[key]
        if flag == true and M.isPlainKey(key) then
          if count(station.import.items) < M.MAX_RULES then
            station.import.items[key] = true
          else
            problems[#problems + 1] = "station " .. raw.id .. " has more than " .. M.MAX_RULES .. " import items"
          end
        end
      end
    end
  end
  return station
end

-- True for a file table written by a newer vault (a version number above VERSION): its shape may differ
-- (stations need not be a table), but it is the newer read-only case, never garbled.
function M.isNewer(data)
  return saveFile.isNewer(data, M.VERSION)
end

-- The file's data when its text is a usable stations file (a table with a stations table, or any table of a
-- newer version), else nil: what save_file.read uses to decide between the file and its backup. A newer
-- file is never passed over for an older backup (the first save would then drop what the newer vault wrote).
function M.parse(text)
  local ok, data = pcall(textutils.unserialize, text)
  if ok and type(data) == "table" and (type(data.stations) == "table" or M.isNewer(data)) then
    return data
  end
  return nil
end

-- Returns a store. A missing file gives an empty writable store. A garbled file falls back to its .bak
-- (store.backup = { when, source }); only when neither is usable is the store "garbled".
function M.load(path)
  path = path or M.PATH
  if not fs.exists(path) and not fs.exists(path .. ".bak") then
    return newStore(path)
  end
  local data, info = saveFile.read(path, M.parse)
  if data == nil then
    return newStore(path, true, "file is unreadable: " .. (info and info.source or path), "garbled")
  end
  local function withSource(store)
    if info.backup then
      store.backup = { when = info.when, source = info.source }
      store.mainBad = info.mainBad -- the next save replaces the garbled main and keeps the backup
    end
    return store
  end
  if data.version ~= M.VERSION then
    local store = withSource(newStore(path, true, "file has unknown version " .. tostring(data.version), "newer"))
    local entries = data.stations
    if type(entries) ~= "table" then
      -- A shape this code does not know: the station names come from the older backup, for exclusion only
      -- (fail closed: those chests stay out of storage). The newer file stays as it is, the store read-only.
      local old = saveFile.readBackup(path, M.parse)
      entries = {}
      if old and type(old.stations) == "table" then
        for _, raw in ipairs(old.stations) do
          excludeSkipped(store, raw)
        end
        store.namesFromBackup = true
        store.problem = store.problem .. "; station chests from its backup stay excluded"
      end
    end
    for _, raw in ipairs(entries) do
      if type(raw) == "table" and validId(raw.id) and type(raw.name) == "string" and validPeripheral(raw.peripheral)
        and #store.stations < M.MAX_STATIONS and not M.find(store, raw.id) then
        store.stations[#store.stations + 1] = newStation(raw.id, raw.name, raw.peripheral)
      else
        excludeSkipped(store, raw)
      end
    end
    noteDropped(store)
    return store
  end
  local store = withSource(newStore(path))
  local problems = {}
  for _, raw in ipairs(data.stations) do
    local station
    if #store.stations >= M.MAX_STATIONS then
      problems[#problems + 1] = "more than " .. M.MAX_STATIONS .. " stations"
    else
      station = readStation(store, raw, problems)
    end
    if not station then
      excludeSkipped(store, raw)
    else
      store.stations[#store.stations + 1] = station
      if station.id >= store.nextId then
        store.nextId = station.id + 1
      end
    end
  end
  if type(data.nextId) == "number" and data.nextId == math.floor(data.nextId) and data.nextId > store.nextId then
    store.nextId = data.nextId
  end
  if #problems > 0 then
    store.problem = "stations file kept only what fits: " .. problems[1]
  end
  noteDropped(store)
  return store
end

-- Returns true, or false and a message.
function M.save(store)
  if store.readOnly then
    return false, "Cannot save stations: " .. tostring(store.problem)
  end
  local ok, err = saveFile.save(store.path, textutils.serialize({
    version = M.VERSION, nextId = store.nextId, stations = store.stations,
  }), { replaceBad = store.mainBad })
  if not ok then
    return false, "Cannot save stations: " .. tostring(err)
  end
  store.mainBad = nil
  return true
end

-- Saves after a change already made in memory; undo() puts memory back when the save fails.
local function finish(store, undo)
  local ok, err = M.save(store)
  if not ok then
    undo()
    return false, err
  end
  return true
end

local function writable(store)
  if store.readOnly then
    return false, "Cannot save stations: " .. tostring(store.problem)
  end
  return true
end

-- Checks writable and the station; returns the station, or nil and a message.
local function target(store, id)
  local ok, msg = writable(store)
  if not ok then
    return nil, msg
  end
  local station = M.find(store, id)
  if not station then
    return nil, "No such station"
  end
  return station
end

-- Returns the new station, or nil and a message.
function M.add(store, name, peripheral)
  local ok, msg = writable(store)
  if not ok then
    return nil, msg
  end
  if #store.stations >= M.MAX_STATIONS then
    return nil, "At most " .. M.MAX_STATIONS .. " stations"
  end
  local trimmed, why = M.validName(store, name)
  if not trimmed then
    return nil, why
  end
  if not validPeripheral(peripheral) then
    return nil, "Not a valid inventory name"
  end
  local station = newStation(store.nextId, trimmed, peripheral)
  store.nextId = store.nextId + 1
  store.stations[#store.stations + 1] = station
  local saved, err = finish(store, function()
    store.stations[#store.stations] = nil
    store.nextId = station.id
  end)
  if not saved then
    return nil, err
  end
  return station
end

function M.rename(store, id, name)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  local trimmed, why = M.validName(store, name, id)
  if not trimmed then
    return false, why
  end
  local before = station.name
  station.name = trimmed
  return finish(store, function() station.name = before end)
end

function M.remove(store, id)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  local index
  for i, other in ipairs(store.stations) do
    if other == station then
      index = i
    end
  end
  table.remove(store.stations, index)
  return finish(store, function() table.insert(store.stations, index, station) end)
end

function M.setPeripheral(store, id, peripheral)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  if not validPeripheral(peripheral) then
    return false, "Not a valid inventory name"
  end
  local before = station.peripheral
  station.peripheral = peripheral
  return finish(store, function() station.peripheral = before end)
end

-- Sets a value in a table keyed by plain key (keep, import items); value nil removes. Caps new kinds.
local function setRule(store, id, field, key, value, check)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  if not M.isPlainKey(key) then
    return false, "Only plain items can be kept"
  end
  if value ~= nil and check and not validAmount(value) then
    return false, "Amount must be a whole number from 1 to " .. M.MAX_AMOUNT
  end
  local holder = field == "items" and station.import.items or station.keep
  local before = holder[key]
  if before == nil and value ~= nil and #key > M.MAX_RULE_KEY then
    return false, M.KEY_TOO_LONG
  end
  if before == nil and value == nil then
    return true
  end
  if before == nil and count(holder) >= M.MAX_RULES then
    return false, "At most " .. M.MAX_RULES .. (field == "items" and " import items" or " keep rules")
  end
  holder[key] = value
  return finish(store, function() holder[key] = before end)
end

function M.setKeep(store, id, key, amount)
  if amount == nil then
    return false, "Amount must be a whole number from 1 to " .. M.MAX_AMOUNT
  end
  return setRule(store, id, "keep", key, amount, true)
end

function M.removeKeep(store, id, key)
  return setRule(store, id, "keep", key, nil, false)
end

function M.addImport(store, id, key)
  return setRule(store, id, "items", key, true, false)
end

function M.removeImport(store, id, key)
  return setRule(store, id, "items", key, nil, false)
end

-- Everything keeps the filter list (import.items) and ignores it while on (all means everything above
-- keep and pushed); only the flag changes.
function M.setImportAll(store, id, flag)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  local before = station.import.all
  station.import.all = flag == true
  return finish(store, function() station.import.all = before end)
end

-- Marks a chest that was storage as being emptied back into storage (see vault.stations); only a real true
-- sets it. Inert in a newer file: that store is read-only, so nothing here saves.
function M.setEvacuating(store, id, flag)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  local before = station.evacuating
  station.evacuating = flag == true
  return finish(store, function() station.evacuating = before end)
end

-- Relink in one save: the station's inventory becomes `peripheral`, and `onStorage` says whether that
-- inventory was storage. A storage chest is emptied back into storage (evacuating = true) and the pushed
-- protection of the old chest is dropped; any other inventory keeps its pushed amounts and is never emptied
-- (evacuating = false, also when the station was still emptying the old one). Name and rules stay. All of it
-- is saved once and undone together when the save fails.
function M.relink(store, id, peripheral, onStorage)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  if not validPeripheral(peripheral) then
    return false, "Not a valid inventory name"
  end
  local before = { peripheral = station.peripheral, evacuating = station.evacuating, pushed = station.pushed }
  station.peripheral = peripheral
  station.evacuating = onStorage == true
  if onStorage then
    station.pushed = {}
  end
  return finish(store, function()
    station.peripheral, station.evacuating, station.pushed = before.peripheral, before.evacuating, before.pushed
  end)
end

-- Replaces the whole pushed table; entries at 0 are dropped.
function M.setPushed(store, id, pushed)
  local station, msg = target(store, id)
  if not station then
    return false, msg
  end
  if type(pushed) ~= "table" then
    return false, "Pushed amounts must be a table"
  end
  local copy = {}
  for key, amount in pairs(pushed) do
    if not M.isPlainKey(key) then
      return false, "Only plain items can be kept"
    end
    if amount ~= 0 then
      if #key > M.MAX_RULE_KEY and station.pushed[key] == nil then
        return false, M.KEY_TOO_LONG
      end
      if not validAmount(amount) then
        return false, "Amount must be a whole number from 1 to " .. M.MAX_AMOUNT
      end
      copy[key] = amount
    end
  end
  if count(copy) > M.MAX_RULES then
    return false, "At most " .. M.MAX_RULES .. " pushed item kinds"
  end
  local before = station.pushed
  station.pushed = copy
  return finish(store, function() station.pushed = before end)
end

return M
