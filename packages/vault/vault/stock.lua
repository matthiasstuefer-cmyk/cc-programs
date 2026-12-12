-- vault stock keeper: the built-in extension vault.main always loads first. It owns the Stock view
-- (targets: keep at least N of an item), the "Keep N" tooltip in the normal view, the low-stock status
-- line and the restocking that runs on vault's status timer (tick). Producing the items is left to the
-- other extensions through api.restock (the crafter answers it); without one the view and the status
-- line still show what is low.
--
-- Keys used here (all start with "@", so vault never takes items for them):
--   @stock             the Stock tile in the normal view, opens the view
--   @stockback         the Back tile inside the view (vault's own "@back" never reaches an extension
--                      view, so this one has its own key)
--   @stock:<plainKey>  an item tile inside the view
--   @stockset:<plainKey>  the key of the "Keep at least" amount box; its answer is a terminal_request
-- Targets are shared by every player and saved by vault.stock_targets.
-- Station demand (api.demand: what the stations want from storage) counts towards the amount to keep: an
-- item's effective target is its stock target plus that demand, recomputed on every tick, render and status
-- pass and never saved; a demand-only item is restocked too. The keeper's `spare` holds back only the saved targets; vault's restock spare (what a restock hook receives) also subtracts the demand.
local storage = require("cc_storage_terminal.storage_index")
local targets = require("vault.stock_targets")
local keeperLib = require("vault.stock_keeper")
local safe = require("vault.safe_results")

local M = { name = "stock" }

local VIEW = "@stock"
local BACK = "@stockback"
local ITEM_PREFIX = "@stock:"
local SET_PREFIX = "@stockset:"
local STACK_BUTTON = 1 -- CC's mouse_click numbering: 1 is left
local DEFAULT_TARGET = 64
local MAX_TOOLTIP = 120 -- characters of the failure reason shown in a tooltip
local GRID_WIDTH = 9

local api
local store -- the saved targets
local keeper -- stock_keeper state: round-robin cursor and back-offs
local inView -- { [player] = true } for players whose view this extension opened
local reasons -- { [plainKey] = last reason restocking could not run }

local function countOf(key)
  return storage.count(api.getIndex(), key)
end

local function itemId(key)
  return (storage.parseKey(key))
end

local function pretty(key)
  return storage.prettyName(key)
end

local function clip(text)
  if #text > MAX_TOOLTIP then
    return string.sub(text, 1, MAX_TOOLTIP - 3) .. "..."
  end
  return text
end

-- The effective targets of this moment as an array in key order: every stock target plus every item
-- the stations want from storage (api.demand, asked once per call here). Each row is { key, stock,
-- demand, want } with stock = the saved target (0 for a demand-only item) and want = stock + demand.
-- Nothing here is saved or limited by MAX_TARGETS.
local function effectiveTargets()
  local demand = api.demand()
  local rows = {}
  for _, key in ipairs(targets.keys(store)) do
    local stock, extra = store.targets[key], demand[key] or 0
    rows[#rows + 1] = { key = key, stock = stock, demand = extra, want = stock + extra }
  end
  local own = #rows
  for key, extra in pairs(demand) do
    if store.targets[key] == nil and extra > 0 then
      rows[#rows + 1] = { key = key, stock = 0, demand = extra, want = extra }
    end
  end
  if #rows > own then
    table.sort(rows, function(a, b) return a.key < b.key end)
  end
  return rows
end

-- The rows below their effective amount as { key, have, want }.
local function lowTargets(rows)
  local low = {}
  for _, row in ipairs(rows) do
    local have = countOf(row.key)
    if have < row.want then
      low[#low + 1] = { key = row.key, have = have, want = row.want }
    end
  end
  return low
end

function M.init(vaultApi)
  api = vaultApi
  store = targets.load()
  keeper = keeperLib.new()
  inView, reasons = {}, {}
  if store.problem then
    print("Stock targets: " .. store.problem .. " (read-only)")
  end
  if store.backup then
    local text = store.mainBad and ("Stock targets file could not be read: using its backup " .. store.backup.when)
      or ("Stock targets file was missing: using its backup " .. store.backup.when .. "; the latest change may be lost")
    print(text)
    api.notify(text, colors.orange, "Stock")
  end
  api.setSpare(keeperLib.spare(store, countOf, api.reserved))
end

function M.tiles(player)
  return { { name = "minecraft:chest", key = VIEW, label = "Stock" } }
end

-- Normal view: a "Keep N" tooltip line on every tile that stands for the plain item (not a variant tile).
function M.entries(player, query, entries)
  for _, entry in ipairs(entries) do
    if entry.key == nil or entry.key == entry.name then
      local want = store.targets[storage.plainKey(entry.name)]
      if want then
        local tooltip = {}
        for _, line in ipairs(entry.tooltip or {}) do
          tooltip[#tooltip + 1] = line
        end
        tooltip[#tooltip + 1] = "Keep " .. want
        entry.tooltip = tooltip
      end
    end
  end
  return 0
end

-- The Stock view for one player: Below target, Kept and Items, all filtered by the player's query.
function M.render(player, viewKey, query)
  if viewKey ~= VIEW then
    return false
  end
  local index = api.getIndex()
  local lowGroup = { id = "stock_low", title = "Below target", color = colors.orange }
  local keptGroup = { id = "stock_kept", title = "Kept" }
  local itemsGroup = { id = "stock_items", title = "Items" }
  local low, kept, items = {}, {}, {}
  local isTarget = {}

  for _, row in ipairs(effectiveTargets()) do
    local key, want = row.key, row.want
    local id = itemId(key)
    local have = countOf(key)
    -- A demand-only item is a target only while storage cannot cover the demand; otherwise it is a plain item.
    if row.stock > 0 or have < want then
      isTarget[id] = true
      if #key + #ITEM_PREFIX <= storage.MAX_KEY and storage.matchesQuery(id, query) then
        -- The tile is the id itself, also with nothing in storage: the terminal knows the icon and the name.
        local entry = { name = id, count = have, key = ITEM_PREFIX .. key }
        local tooltip = {}
        if row.stock > 0 then
          tooltip[1] = have < want and string.format("Keep %d, %d missing", row.stock, want - have)
            or ("Keep " .. row.stock)
        end
        if row.demand > 0 then
          tooltip[#tooltip + 1] = "Stations want " .. row.demand
        end
        if have < want then
          entry.group = lowGroup.id
          if reasons[key] then
            tooltip[#tooltip + 1] = clip(reasons[key])
          end
          if row.stock == 0 then
            tooltip[#tooltip + 1] = "Click: creates a real Stock target"
          end
          entry.tooltip = tooltip
          low[#low + 1] = entry
        else
          entry.group = keptGroup.id
          if row.stock == 0 then
            tooltip[#tooltip + 1] = "Click: creates a real Stock target"
          end
          entry.tooltip = tooltip
          kept[#kept + 1] = entry
        end
      end
    end
  end

  local room = storage.MAX_RESULTS - #low - #kept - 1 -- the Back tile
  local found = storage.search(index, query)
  for _, item in ipairs(found) do
    if #items >= room then
      break
    end
    local key = storage.plainKey(item.name)
    if not isTarget[item.name] and #key + #ITEM_PREFIX <= storage.MAX_KEY then
      items[#items + 1] = {
        name = item.name, count = item.count, key = ITEM_PREFIX .. key, group = itemsGroup.id,
        tooltip = { "Click: keep at least" },
      }
    end
  end

  local groups, entries = {}, {}
  for _, part in ipairs({ { lowGroup, low }, { keptGroup, kept }, { itemsGroup, items } }) do
    if #part[2] > 0 then
      groups[#groups + 1] = part[1]
    end
  end
  if #groups == 0 then
    groups[1] = itemsGroup
  end
  entries[1] = {
    name = "minecraft:arrow", key = BACK, count = 0, label = "Back",
    group = groups[1].id, column = GRID_WIDTH, row = 1,
  }
  for _, list in ipairs({ low, kept, items }) do
    for _, entry in ipairs(list) do
      entries[#entries + 1] = entry
    end
  end

  local ok, err = safe.send(api, player, entries, groups, "Stock") -- unknown items (a removed mod) show as barriers
  if not ok then
    print("setResults failed: " .. tostring(err))
  end
  return true
end

local function openPrompt(player, key)
  local id = itemId(key)
  local default = math.max(1, math.min(targets.MAX_AMOUNT, store.targets[key] or DEFAULT_TARGET))
  local ok, opened = false, false
  if #SET_PREFIX + #key <= storage.MAX_KEY then
    ok, opened = pcall(api.promptAmount, player, SET_PREFIX .. key, default, { confirm = "Keep at least", item = id })
  end
  if not ok or opened == false then
    api.notify("Cannot ask an amount for " .. pretty(key), colors.orange, "Stock")
    api.updateStatus()
  end
end

-- Sets (or with 0 removes) a target and shows the result to everyone; a refusal becomes a notice.
local function setTarget(key, amount)
  local ok, message = targets.set(store, key, amount)
  if not ok then
    api.notify(message, colors.orange, "Stock")
  end
  reasons[key] = nil
  api.refreshAll()
end

function M.menuClick(player, key, button, shift)
  if key == VIEW then
    if button == STACK_BUTTON then
      inView[player] = true
      api.setView(player, VIEW)
      api.refreshPlayer(player)
    end
    return true
  elseif key == BACK then
    if inView[player] then
      inView[player] = nil
      api.setView(player, nil)
      api.refreshPlayer(player)
    end
    return true
  elseif string.sub(key, 1, #ITEM_PREFIX) ~= ITEM_PREFIX then
    return false
  end

  -- Inside the view only: a stray tile click from before the view was applied does nothing.
  if not inView[player] or button ~= STACK_BUTTON then
    return true
  end
  local itemKey = string.sub(key, #ITEM_PREFIX + 1)
  local id, variant = storage.parseKey(itemKey)
  if id == "" or variant ~= "" then
    api.notify("Only plain items can be kept", colors.orange, "Stock")
    api.updateStatus()
  elseif shift == true then
    if store.targets[itemKey] then
      setTarget(itemKey, 0)
    end
  else
    openPrompt(player, itemKey)
  end
  return true
end

-- The answer of the "Keep at least" box.
function M.event(event, a, b, c, d)
  if event == "terminal_close" and a == api.terminalName then
    if inView[b] then
      inView[b] = nil
      api.setView(b, nil)
    end
    return false
  end
  if event ~= "terminal_request" or a ~= api.terminalName or type(c) ~= "string"
      or string.sub(c, 1, #SET_PREFIX) ~= SET_PREFIX then
    return false
  end
  local key = string.sub(c, #SET_PREFIX + 1)
  if type(d) == "number" and d == math.floor(d) and d >= 0 and d <= targets.MAX_AMOUNT then
    setTarget(key, d)
  else
    api.notify("Amount must be a whole number from 0 to " .. targets.MAX_AMOUNT, colors.orange, "Stock")
    api.updateStatus()
  end
  return true
end

-- One line while anything is below target: the first low item and how many more there are.
function M.status()
  local low = lowTargets(effectiveTargets())
  if #low == 0 then
    return {}
  end
  local text = string.format("Low: %s %d/%d", pretty(low[1].key), low[1].have, low[1].want)
  if #low > 1 then
    text = text .. " +" .. (#low - 1)
  end
  return { { text = text, color = colors.orange } }
end

-- On vault's status timer: asks for the missing amount of every due target. A failure with a reason is
-- shown once (one notice for all failures of this tick) and the item then rests (stock_keeper's back-off).
function M.tick(now)
  -- A waiting restart must not starve: no automatic restocks until it is done (player orders are not affected).
  if api.restartPending and api.restartPending() then
    return
  end
  local rows = effectiveTargets()
  local wants = {}
  for _, row in ipairs(rows) do
    wants[row.key] = row.want
  end
  local due = keeperLib.due(keeper, { targets = wants }, countOf, now)
  local failures, changed = {}, false
  for _, item in ipairs(due) do
    local made, reason = api.restock(item.key, item.missing)
    if made > 0 then
      -- One refresh below shows the new reservations of every order queued in this tick.
      reasons[item.key], changed = nil, true
    elseif reason then
      keeperLib.failed(keeper, item.key, countOf(item.key), now)
      reasons[item.key], changed = reason, true
      failures[#failures + 1] = "Cannot restock " .. pretty(item.key) .. ": " .. reason
    end
  end
  -- A reason stays only while its target (stock target plus station demand) is still below its amount.
  for key in pairs(reasons) do
    local want = wants[key]
    if not want or countOf(key) >= want then
      reasons[key], changed = nil, true
    end
  end
  if #failures > 0 then
    api.notify(table.concat(failures, "\n"), colors.orange, "Stock")
  end
  if changed then
    api.refreshAll()
  end
end

return M
