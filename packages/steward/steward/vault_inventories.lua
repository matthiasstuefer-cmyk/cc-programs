-- Reads the inventories on the vault's wired network that are not storage: stations, furnaces and any other
-- inventory block. Read only, bounded, and run only when the steward asks.
local text = require("ui_lib.text")
local clean = require("net_lib.message").clean
local proto = require("steward.vault_proto")

local M = { MAX_CALLS = 64 }

local FURNACES = { ["minecraft:furnace"] = true, ["minecraft:blast_furnace"] = true, ["minecraft:smoker"] = true }

local function setOf(names)
  local set = {}
  for _, name in ipairs(names or {}) do set[name] = true end
  return set
end

-- { [peripheral name] = station name }. An old vault has no stations table: nothing is labelled.
local function stationLabels(api)
  local labels = {}
  if type(api.stations) ~= "function" then return labels end
  local ok, handle = pcall(api.stations)
  if not ok or type(handle) ~= "table" or type(handle.list) ~= "function" then return labels end
  local listed, rows = pcall(handle.list)
  for _, row in ipairs(listed and type(rows) == "table" and rows or {}) do
    if type(row.peripheral) == "string" and type(row.name) == "string" and labels[row.peripheral] == nil then
      labels[row.peripheral] = row.name
    end
  end
  return labels
end

local function slotOf(stack)
  if type(stack) ~= "table" or type(stack.name) ~= "string" or type(stack.count) ~= "number" or stack.count < 1 then
    return nil
  end
  local name = clean(text.prettyName(stack.name), proto.MAX_NAME)
  if name == "" then return nil end
  return { name = name, count = math.floor(stack.count) }
end

local function sortedSlots(list)
  local numbers = {}
  for slot in pairs(list) do
    if type(slot) == "number" then numbers[#numbers + 1] = slot end
  end
  table.sort(numbers)
  return numbers
end

-- Peripherals that are never an inventory: not worth a list call.
local NOT_INVENTORIES = {
  modem = true, monitor = true, computer = true, turtle = true, speaker = true, printer = true, drive = true,
}

local function isFurnace(types)
  -- getType returns every type the peripheral has.
  for _, kind in ipairs(types) do
    if FURNACES[kind] then return true end
  end
  return false
end

local function neverInventory(types)
  for _, kind in ipairs(types) do
    if NOT_INVENTORIES[kind] then return true end
  end
  return false
end

-- filter: lowercase substring of the label (a station's name, else the peripheral name), of the peripheral
-- name, or of "furnace" for a furnace-kind row.
-- opts: budget (peripheral calls of every kind, default MAX_CALLS), yield (called between candidates).
-- A candidate costs one getType call (never-inventory types such as modems stop there) and, when it may be
-- an inventory, one list call: a peripheral is an inventory when its `list` call answers a table. getNames
-- costs one.
-- Returns { list = { { name, kind, slots, input?, fuel?, output? } }, truncated }.
-- truncated is set when the budget ends the scan with a matching name left unread, and when the row cap is
-- reached with one more inventory confirmed to exist (trailing modems do not count).
function M.read(api, filter, opts)
  opts = opts or {}
  local budget = opts.budget or M.MAX_CALLS
  filter = filter and filter:lower() or ""
  local index = api.getIndex()
  local skip = setOf(index and index.names)
  for _, name in ipairs(index and index.failed or {}) do skip[name] = true end
  if api.terminalName then skip[api.terminalName] = true end
  local labels = stationLabels(api)
  local furnaceFilter = filter ~= "" and ("furnace"):find(filter, 1, true) ~= nil

  local calls = 0
  local result = { list = {}, truncated = false }
  if calls >= budget then
    result.truncated = true
    return result
  end
  calls = calls + 1
  local names, seen = {}, {}
  for _, name in ipairs(peripheral.getNames()) do
    if type(name) == "string" and not skip[name] and not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)

  local attempts = 0
  for _, name in ipairs(names) do
    local label = clean(labels[name] or name, proto.MAX_NAME)
    local nameHit = filter == "" or label:lower():find(filter, 1, true) ~= nil
      or name:lower():find(filter, 1, true) ~= nil
    if label ~= "" and (nameHit or furnaceFilter) then
      -- Room for the type lookup and the read: a row is never cut off from its kind.
      if calls + 2 > budget then
        result.truncated = true
        break
      end
      if attempts > 0 and opts.yield then opts.yield() end
      attempts = attempts + 1
      calls = calls + 1
      local typed, types = pcall(function() return { peripheral.getType(name) } end)
      types = typed and types or {}
      local furnace = isFurnace(types)
      if not neverInventory(types) and (nameHit or furnace) then
        calls = calls + 1
        local ok, list = pcall(peripheral.call, name, "list")
        if ok and type(list) == "table" then
          if #result.list >= proto.MAX_INVENTORIES then
            result.truncated = true -- one more inventory exists past the cap
            break
          end
          local kind = furnace and "furnace" or labels[name] and "station" or "inventory"
          local row = { name = label, kind = kind, slots = {} }
          for _, slot in ipairs(sortedSlots(list)) do
            local entry = slotOf(list[slot])
            if entry and #row.slots < proto.MAX_SLOTS then row.slots[#row.slots + 1] = entry end
          end
          if kind == "furnace" then
            row.input, row.fuel, row.output = slotOf(list[1]), slotOf(list[2]), slotOf(list[3])
          end
          result.list[#result.list + 1] = row
        end
      end
    end
  end
  return result
end

return M
