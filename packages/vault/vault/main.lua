-- The body of the vault program: the ROM storage_demo (search, take, deposit, folders, the
-- wireless relay) grown up with per-player pins, a config file (/.storage_demo.dat, the name the
-- demo had before the split), themes, promptSteps and extension hooks. Extensions add features
-- through optional hooks: see "Extending vault" in help storage_terminal.
-- The ROM demo (cc_storage_terminal.demo) is the small reference without these.
local storage = require("cc_storage_terminal.storage_index")
local remote = require("cc_storage_terminal.remote")
local stationsStore = require("vault.stations_store")
local saveFile = require("vault.save_file")

local M = {}

local CONFIG_PATH = "/.storage_demo.dat"
local FIRST_OUTPUT_SLOT = 10
local DEMAND_MAX = 1000000 -- cap on one key's summed api.demand
-- Button numbers are CC's own (mouse_click): 1 left, 2 right, 3 middle.
local STACK_BUTTON = 1
local ONE_BUTTON = 2
local MIDDLE_BUTTON = 3 -- left to extensions (the crafter orders with it); never pins
local MAX_PROMPT_AMOUNT = 1000000 -- the terminal's amount limit
local PROMPT_CONFIRM = "Take"
local PINS_PATH = "/.storage_demo_pins.dat"
local MAX_ITEM_ID = 256
local BACK_KEY = "@back"
local PINNED_GROUP = "@pinned" -- group ids starting with @ belong to the demo
local ITEMS_GROUP = "@items"
-- The one untitled group that holds every item when tiles are shown (id kept from the crafter).
local TILES_GROUP = "items"
local GRID_WIDTH = 9 -- cells per row of the terminal grid
local NOTICE_SECONDS = 10
local MAX_QUEUE = 512
local WAKE = "storage_demo_wake"
local IDLE_CHECK = "vault_idle_check" -- queued when the last tracked call ends
local STOP = {}

-- terminal: peripheral name, "" = the first storage_terminal found.
-- chests: list of chest names, empty = every inventory peripheral except the terminal.
-- theme: the screen's colours, "dark" (default), "vanilla" or a setTheme table such as
-- { base = "dark", accent = 0xFF8800 }; one the terminal refuses is reported and "dark" is used.
-- statusScale: the status panel's text scale, 0.5, 0.75 or 1 (the panel is narrow, so 0.75 by default).
-- It is applied here: every status entry gets this `scale` unless it names its own.
-- promptSteps: the amount box's step buttons, each adds its value (up to 8 non-zero whole numbers;
-- {} for none). The terminal checks them; one it refuses is reported once and the defaults are used.
local DEFAULTS = {
  terminal = "",
  chests = {},
  statusSeconds = 30,
  statusScale = 0.75,
  theme = "dark",
  promptSteps = { -10, -1, 1, 10 }
}

local defaults
local settings
local terminalName
local terminal
local remoteBase -- the rednet relay for the access card, nil without a wireless modem
local index
local state
local statusTimer
local noticeTimer
local pins -- { [player] = { itemId, ... } } in pin order, at most storage.MAX_PINS each
local views -- { [player] = itemId } for players looking inside a folder (or "@..." in an extension view), in memory only
local remoteViewers -- { [player] = true } for viewers who opened the terminal remotely
local exts -- { { mod, name, disabled }, ... }; the first is the built-in stock extension, the second the stations one
local stockExt -- its record (api.restock skips only this one: the stock keeper is the caller)
local stationsExt -- the built-in stations extension's record
local excludedNoted -- { [peripheralName] = true }: names already reported as dropped from the chests list; cleared when the name leaves the excluded union
local changes -- how many vault-driven changes afterChange has seen (api.changeCount)
local spare -- fn(plainKey) -> n, set by the stock extension through api.setSpare
local extEvents -- { [eventName] = true } forwarded to the extensions
local commandsExt -- the built-in remote commands extension's record (vault/commands.lua)
local settingsBad -- the settings file was unreadable at start and a good backup was used: the first save replaces it
local outside = 0 -- station moves and deliveries running in an extension's own coroutine (see tracked)
local handling -- true while the worker runs one event (a deposit, a station move, a tick): not a safe point to restart
local queue, queueHead, queueTail, pendingSearch, pendingDeposit
local terminateCount -- terminates seen; the second one stops at once

-- Config: /.storage_demo.dat on the computer (the ROM itself is read-only). Missing keys fall
-- back to the defaults and the file is created with them on the first run.
local function copy(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for key, inner in pairs(value) do
    out[key] = copy(inner)
  end
  return out
end

-- A list (such as chests or promptSteps) is replaced whole; other tables merge key by key.
local function isList(value)
  return type(value) == "table" and value[1] ~= nil
end

local function merge(base, loaded)
  local out = copy(base)
  if type(loaded) ~= "table" then
    return out
  end
  for key, value in pairs(loaded) do
    if type(value) == "table" and type(out[key]) == "table" and not isList(value) and not isList(out[key]) then
      out[key] = merge(out[key], value)
    else
      out[key] = value
    end
  end
  return out
end

local function parseSettings(text)
  local ok, data = pcall(textutils.unserialize, text)
  if ok and type(data) == "table" then
    return data
  end
end

local function loadSettings()
  settingsBad = false
  if not fs.exists(CONFIG_PATH) and not fs.exists(CONFIG_PATH .. ".bak") then
    local handle = fs.open(CONFIG_PATH, "w")
    if handle then
      handle.write(textutils.serialize(defaults))
      handle.close()
    end
    return copy(defaults)
  end
  -- A save cut off between its two moves leaves only the .bak: it is the good copy (api.saveSettings).
  local data, info = saveFile.read(CONFIG_PATH, parseSettings)
  settingsBad = info ~= nil and info.mainBad == true
  return merge(defaults, data)
end

-- Writes `settings` to /.storage_demo.dat atomically (the one writer of the file for the program and its
-- extensions; api.saveSettings). Returns true, or false and the reason.
local function saveSettings()
  local encoded, text = pcall(textutils.serialize, settings)
  if not encoded then
    return false, "cannot encode the settings: " .. tostring(text)
  end
  local ok, reason = saveFile.save(CONFIG_PATH, text, { replaceBad = settingsBad })
  if ok then
    settingsBad = false
  end
  return ok, reason
end

-- Pins: a missing or broken file means no pins. Only plain item id strings are kept, at most
-- storage.MAX_PINS per player.
local function loadPins()
  local loaded = {}
  if not fs.exists(PINS_PATH) then
    return loaded
  end
  local handle = fs.open(PINS_PATH, "r")
  if not handle then
    return loaded
  end
  local text = handle.readAll()
  handle.close()
  local ok, data = pcall(textutils.unserialize, text)
  if not ok or type(data) ~= "table" then
    return loaded
  end
  for player, list in pairs(data) do
    if type(player) == "string" and type(list) == "table" then
      local clean, seen = {}, {}
      for _, item in ipairs(list) do
        if #clean >= storage.MAX_PINS then
          break
        end
        if type(item) == "string" and item ~= "" and #item <= MAX_ITEM_ID and not seen[item] then
          seen[item] = true
          clean[#clean + 1] = item
        end
      end
      if #clean > 0 then
        loaded[player] = clean
      end
    end
  end
  return loaded
end

local function savePins()
  local handle = fs.open(PINS_PATH, "w")
  if not handle then
    print("Could not save " .. PINS_PATH)
    return
  end
  handle.write(textutils.serialize(pins))
  handle.close()
end

-- Extensions. Every call into one goes through callExt: an error disables that extension with one
-- printed line and the demo carries on.
local function disable(ext, err)
  ext.disabled = true
  print("Extension " .. ext.name .. " disabled: " .. tostring(err))
end

local function callExt(ext, hook, ...)
  local fn = ext.mod[hook]
  if ext.disabled or fn == nil then
    return nil
  end
  if type(fn) ~= "function" then
    disable(ext, hook .. " is not a function")
    return nil
  end
  local ok, first, second, third = pcall(fn, ...)
  if not ok then
    -- A terminate that reaches a hook is the program's, not the extension's fault.
    if tostring(first):match("Terminated$") then
      error(first, 0)
    end
    disable(ext, first)
    return nil
  end
  return first, second, third
end

-- first: true when an extension answers truthy (later ones are skipped). each: the answers of every
-- enabled extension as { first, second } pairs.
local function first(hook, ...)
  for _, ext in ipairs(exts) do
    if callExt(ext, hook, ...) then
      return true
    end
  end
  return false
end

local function each(hook, ...)
  local answers = {}
  for _, ext in ipairs(exts) do
    local one, two = callExt(ext, hook, ...)
    answers[#answers + 1] = { one, two }
  end
  return answers
end

-- Takes what the program required (a table, or whatever it got) and keeps one record per extension;
-- the config keys an extension owns join the defaults, never replacing the demo's own.
local function loadExtensions(given)
  local list = {}
  for position = 1, type(given) == "table" and (given.n or #given) or 0 do
    local mod = given[position]
    local ext = { mod = mod, name = "#" .. position, disabled = false }
    if type(mod) ~= "table" then
      ext.mod = {}
      disable(ext, "not a table (" .. type(mod) .. ")")
    else
      ext.name = type(mod.name) == "string" and mod.name or ext.name
      for _, field in ipairs({ "defaults", "events" }) do
        if mod[field] ~= nil and type(mod[field]) ~= "table" then
          disable(ext, field .. " is not a table")
        end
      end
      if mod.task ~= nil and type(mod.task) ~= "function" then
        disable(ext, "task is not a function")
      end
      for key, value in pairs(not ext.disabled and mod.defaults or {}) do
        if defaults[key] == nil then
          defaults[key] = copy(value)
        end
      end
    end
    list[#list + 1] = ext
  end
  return list
end

local function anyBusy()
  return first("busy")
end

-- The api's busy: an extension reports busy, or a tracked call is running.
local function busyNow()
  return outside > 0 or anyBusy()
end

-- Wraps a station move or delivery that extensions call from their own coroutines (the steward's task):
-- while one runs, busyNow is true, so a restart waits. When the last one ends the remote commands loop gets
-- an event to re-check a waiting restart. Errors pass through unchanged.
local function tracked(fn)
  return function(...)
    outside = outside + 1
    local result = table.pack(pcall(fn, ...))
    outside = outside - 1
    if outside == 0 then
      os.queueEvent(IDLE_CHECK)
    end
    if not result[1] then
      error(result[2], 0)
    end
    return unpack(result, 2, result.n)
  end
end

local function reservedTotal(key)
  local total = 0
  for _, answer in ipairs(each("reserved", key)) do
    total = total + (tonumber(answer[1]) or 0)
  end
  return total
end

local function isMenuKey(key)
  return type(key) == "string" and string.sub(key, 1, 1) == "@"
end

local function findTerminalName(wanted)
  if wanted and wanted ~= "" then
    return wanted
  end
  for _, name in ipairs(peripheral.getNames()) do
    if peripheral.getType(name) == "storage_terminal" then
      return name
    end
  end
  return nil
end

-- The names no extension may see as storage: the union of every extension's own api.setExcluded list. A
-- list belongs to its extension's record, so it keeps holding after that extension is disabled, and one
-- extension cannot un-exclude another's names.
local function excludedUnion()
  local union = {}
  for _, ext in ipairs(exts or {}) do
    for name in pairs(ext.excluded or {}) do
      union[name] = true
    end
  end
  return union
end

-- The inventories vault treats as storage. The excluded union (stations) is dropped from both the explicit
-- chests list and the automatic one: this is the single place that decides what storage is, so scans,
-- takes, deposits and the crafter's returns never see an excluded chest.
local function chestNames()
  local excluded = excludedUnion()
  -- A name that left the excluded union is reported again if it returns.
  for name in pairs(excludedNoted) do
    if not excluded[name] then excludedNoted[name] = nil end
  end
  if type(settings.chests) == "table" and #settings.chests > 0 then
    local names = {}
    for _, name in ipairs(settings.chests) do
      if type(name) == "string" and excluded[name] then
        if not excludedNoted[name] then
          excludedNoted[name] = true
          print("Station " .. name .. " is not storage")
        end
      else
        names[#names + 1] = name
      end
    end
    return names
  end

  local names = {}
  for _, name in ipairs(peripheral.getNames()) do
    if name ~= terminalName and not excluded[name] and peripheral.hasType(name, "inventory") then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

local function reindex()
  index = storage.scan(chestNames())
end

-- Splits text into lines of at most `width` cells: at spaces, and inside a word only when the word
-- alone is wider. Each "\n" starts a new line.
local function wrap(text, width)
  local lines = {}
  for paragraph in (text .. "\n"):gmatch("(.-)\n") do
    local line = ""
    for word in paragraph:gmatch("%S+") do
      while #word > width do
        if line ~= "" then
          lines[#lines + 1] = line
          line = ""
        end
        lines[#lines + 1] = word:sub(1, width)
        word = word:sub(width + 1)
      end
      if line == "" then
        line = word
      elseif #line + 1 + #word <= width then
        line = line .. " " .. word
      else
        lines[#lines + 1] = line
        line = word
      end
    end
    if line ~= "" then
      lines[#lines + 1] = line
    end
  end
  return lines
end

-- The configured status text scale (settings.statusScale, validated at startup).
local statusScale = DEFAULTS.statusScale

-- Panel lines one status entry takes (as StatusLayout counts them): its text, one more for a progress
-- bar, at least an icon's 16 px; an entry with its own scale is measured in lines of the configured scale.
local function entryLines(entry)
  local line = math.ceil(9 * statusScale)
  local height = math.ceil((entry.progress and 2 or 1) * 9 * (tonumber(entry.scale) or statusScale))
  if entry.icon then
    height = math.max(height, 16)
  end
  return math.ceil(height / line)
end

-- The status panel's size; without a panel (or an older terminal) a width of 23 and no height limit.
local function statusSize()
  local ok, width, height = pcall(terminal.getStatusSize, statusScale)
  if not ok or type(width) ~= "number" or width < 1 or type(height) ~= "number" or height < 1 then
    return 23, math.huge
  end
  return width, height
end

-- Our rule for the status panel: real status (the fill bar, progress, the extensions' lines) on top,
-- the short-lived notice on the bottom lines as a heading line and its text, wrapped to the panel width and
-- never cut off: when the panel is too short, status lines give way from the bottom up, entries with
-- `sticky = true` (an extension's line that must stay visible) after all others.
local function withNotice(entries)
  if not state.notice then
    return entries
  end
  local width, height = statusSize()
  local color = state.noticeColor or colors.lightBlue
  local heading = state.noticeHeading or (state.noticeColor == colors.orange and "Error" or "Info")
  local notice = { { text = heading, color = color } }
  for _, line in ipairs(wrap(state.notice, width)) do
    notice[#notice + 1] = { text = line, color = color }
  end
  local used = #notice
  for _, entry in ipairs(entries) do
    used = used + entryLines(entry)
  end
  -- Entries an extension marked `sticky` give way last (and from the bottom up among themselves).
  while used > height and #entries > 0 do
    local drop = #entries
    for i = #entries, 1, -1 do
      if not entries[i].sticky then
        drop = i
        break
      end
    end
    used = used - entryLines(entries[drop])
    table.remove(entries, drop)
  end
  -- Blank lines down to the notice, so it ends on the panel's last line (setStatus takes 45 entries).
  if height ~= math.huge then
    for _ = 1, math.min(height - used, 45 - #entries - #notice) do
      entries[#entries + 1] = { text = "" }
    end
  end
  for _, entry in ipairs(notice) do
    entries[#entries + 1] = entry
  end
  return entries
end

local function statusEntries()
  local used, capacity = storage.fill(index)
  local entries = {}

  if capacity > 0 then
    local fraction = math.min(1, used / capacity)
    -- The bar shows the percentage; the line says the slots, shorter when it would not fit the panel.
    local text = string.format("Storage %d/%d slots", used, capacity)
    if #text > (statusSize()) then
      text = string.format("%d/%d slots", used, capacity)
    end
    entries[#entries + 1] = { text = text, progress = fraction }
  else
    entries[#entries + 1] = { text = "No storage chests found" }
  end

  if state.progress and type(state.progress.fraction) == "number" then
    entries[#entries + 1] = { text = state.progress.text, progress = math.max(0, math.min(1, state.progress.fraction)) }
  elseif state.progress then
    entries[#entries + 1] = { text = state.progress.text }
  end

  if state.truncated then
    entries[#entries + 1] = {
      text = string.format("Showing %d of %d, narrow the search", state.truncated.shown, state.truncated.total),
      color = colors.yellow
    }
  end
  if state.outputFull then
    entries[#entries + 1] = { text = "Output full", color = colors.orange }
  end
  for _, answer in ipairs(each("status")) do
    for _, entry in ipairs(type(answer[1]) == "table" and answer[1] or {}) do
      -- A copy: `sticky` is vault's own key (setStatus raises on unknown keys) and is stripped below.
      local copy = {}
      for key, value in pairs(type(entry) == "table" and entry or {}) do copy[key] = value end
      entries[#entries + 1] = copy
    end
  end
  entries = withNotice(entries)
  -- The panel-wide scale is applied here: the terminal has only per-entry scales.
  for _, entry in ipairs(entries) do
    entry.scale = entry.scale or statusScale
    entry.sticky = nil
  end
  return entries
end

local function updateStatus()
  local ok, err = pcall(terminal.setStatus, statusEntries())
  if not ok then
    print("setStatus failed: " .. tostring(err))
  end
end

local function kindWord(n)
  return n == 1 and "kind" or "kinds"
end

local prettyName = storage.prettyName

-- Main view entries: an id with 2+ variants becomes a folder tile, one variant with nbt shows
-- that variant. Pinned entries keep the item id as their key (a pin is per item id).
local function foldVariants(entries, playerPins)
  local isPinned = {}
  for _, pinned in ipairs(playerPins) do
    isPinned[pinned] = true
  end
  for _, entry in ipairs(entries) do
    local list = index.variants[entry.name]
    if list and #list >= 2 then
      entry.slot = { list[1].chest, list[1].slot }
      local tooltip = { string.format("%d %s, click to open", #list, kindWord(#list)) }
      for _, line in ipairs(entry.tooltip or {}) do
        tooltip[#tooltip + 1] = line
      end
      entry.tooltip = tooltip
    elseif list and #list == 1 and list[1].nbt then
      entry.slot = { list[1].chest, list[1].slot }
      if not isPinned[entry.name] then
        entry.key = list[1].key
      end
    end
  end
end

-- The detail view of one folder: a Back tile and one tile per variant, at most 1024 entries.
local function sendDetail(player, id, list)
  local entries = {
    { name = "minecraft:arrow", key = BACK_KEY, count = 0, label = "Back", group = "detail", column = 9, row = 1 }
  }
  for _, variant in ipairs(list) do
    if #entries >= storage.MAX_RESULTS then
      break
    end
    local key = variant.key
    if variant.nbt == nil and #storage.plainKey(id) <= storage.MAX_KEY then
      key = storage.plainKey(id) -- the bare id would withdraw every variant
    end
    entries[#entries + 1] = {
      name = id, key = key, count = variant.count, slot = { variant.chest, variant.slot }, group = "detail"
    }
  end
  local groups = { { id = "detail", title = string.format("%s, %d %s", prettyName(id), #list, kindWord(#list)) } }

  local ok, err = pcall(terminal.setResults, player, entries, groups)
  if not ok then
    print("setResults failed: " .. tostring(err))
    return
  end
  if #list > #entries - 1 then
    state.truncated = { shown = #entries - 1, total = #list }
  else
    state.truncated = nil
  end
end

-- The player's pins (the leading entries of searchWithPins) under a "Pinned" heading, the rest under
-- "Items". Groups an extension returned stay as they are, after the pins; the first one gets the
-- "Items" heading when it has none. Returns the groups for setResults.
local function withPinHeading(entries, groups, pinned)
  local out = { { id = PINNED_GROUP, title = "Pinned", color = colors.yellow } }
  if groups == nil then
    out[2] = { id = ITEMS_GROUP, title = "Items" }
  else
    for i, group in ipairs(groups) do
      out[i + 1] = group
    end
    if out[2] and (out[2].title == nil or out[2].title == "") then
      out[2] = copy(out[2])
      out[2].title = "Items"
    end
  end
  for _, entry in ipairs(entries) do
    if pinned[entry] then
      entry.group, entry.column, entry.row = PINNED_GROUP, nil, nil
    elseif groups == nil then
      entry.group = ITEMS_GROUP
    end
  end
  return out
end

-- The menu tiles every enabled extension offers this player (hook tiles(player) -> array of
-- { name, key, label }), right-aligned in row 1: the first tile at the rightmost column, the rest
-- to its left; the built-in stock extension's tile comes after all the others, the stations one after
-- that. Malformed tiles are skipped; at most GRID_WIDTH are kept. Counts are always 0.
local function collectTiles(player, groupId)
  local tiles = {}
  -- The built-in tiles go last, stock then stations then the pairing ones: the given extensions' tiles keep the cells they had
  -- (Teach at column 9).
  local order = {}
  for _, ext in ipairs(exts) do
    if ext ~= stockExt and ext ~= stationsExt and ext ~= commandsExt then order[#order + 1] = ext end
  end
  order[#order + 1] = stockExt
  order[#order + 1] = stationsExt
  order[#order + 1] = commandsExt
  for _, ext in ipairs(order) do
    local list = callExt(ext, "tiles", player)
    if type(list) == "table" then
      for _, tile in ipairs(list) do
        if #tiles < GRID_WIDTH and type(tile) == "table" and type(tile.name) == "string"
            and type(tile.key) == "string" and string.sub(tile.key, 1, 1) == "@"
            and #tile.key <= storage.MAX_KEY and (tile.label == nil or type(tile.label) == "string") then
          tiles[#tiles + 1] = {
            name = tile.name, key = tile.key, label = tile.label, count = 0,
            group = groupId, column = GRID_WIDTH + 1 - (#tiles + 1), row = 1,
          }
        end
      end
    end
  end
  return tiles
end

-- The search result for one viewer: the player's pins first, then stock, then what the extensions
-- add. The list never exceeds the 1024 entry limit. A player inside a folder gets that folder's
-- detail view instead (a folder with no variants left is closed); inside an extension view the
-- extension answers (a view nobody renders is closed).
local function sendResults(player, query)
  local viewId = views[player]
  if isMenuKey(viewId) then
    if first("render", player, viewId, query) then
      return
    end
    views[player] = nil
    viewId = nil
  end
  if viewId then
    local list = index.variants[viewId]
    if list and #list > 0 then
      sendDetail(player, viewId, list)
      return
    end
    views[player] = nil
  end

  local playerPins = pins[player] or {}
  local entries, total = storage.searchWithPins(index, query, playerPins)
  -- searchWithPins lists the pins first and never repeats a pinned id after them.
  local isPin, pinned, anyPinned = {}, {}, false
  for _, name in ipairs(playerPins) do
    isPin[name] = true
  end
  for _, entry in ipairs(entries) do
    if not isPin[entry.name] then break end
    pinned[entry], anyPinned = true, true
  end
  foldVariants(entries, playerPins)

  local groups
  for _, answer in ipairs(each("entries", player, query, entries)) do
    total = total + (tonumber(answer[1]) or 0)
    groups = answer[2] or groups
  end
  -- Tiles need a group to be pinned in (setResults rejects column without one): the extensions'
  -- first group, else one untitled group that holds every item. Items flow around the tiles.
  local tiles = collectTiles(player, groups and groups[1] and groups[1].id or TILES_GROUP)
  if #tiles > 0 then
    if groups == nil then
      groups = { { id = TILES_GROUP, title = "" } }
      for _, entry in ipairs(entries) do
        entry.group = TILES_GROUP
      end
    end
    while #entries > 0 and #entries + #tiles > storage.MAX_RESULTS do
      entries[#entries] = nil
    end
    for _, tile in ipairs(tiles) do
      entries[#entries + 1] = tile
    end
  end
  if anyPinned then
    groups = withPinHeading(entries, groups, pinned)
  end

  local ok, err = pcall(terminal.setResults, player, entries, groups)
  if not ok then
    print("setResults failed: " .. tostring(err))
    return
  end
  local shown = #entries - #tiles -- the tiles are not search results
  if total > shown then
    state.truncated = { shown = shown, total = total }
  else
    state.truncated = nil
  end
end

-- Every viewer gets a fresh list for their own query.
local function refreshAll()
  local ok, viewers = pcall(terminal.getViewers)
  if ok and type(viewers) == "table" then
    local truncated = nil
    for _, viewer in ipairs(viewers) do
      sendResults(viewer.player, viewer.query or "")
      truncated = truncated or state.truncated
    end
    state.truncated = truncated
  end
  updateStatus()
end

-- The progress line belongs to busy extensions: it goes when none is busy any more.
local function afterChange()
  changes = changes + 1
  reindex()
  if not anyBusy() then
    state.progress = nil
  end
  refreshAll()
end

-- A short-lived notice: `text` (a "\n" starts a new line) under `heading`, a few words saying what
-- it is about; without one the heading is "Error" for an orange notice, else "Info".
local initNotices -- while the extensions' init hooks run: the notices they post, shown together afterwards
local function showNotice(text, color, heading)
  if initNotices then
    initNotices[#initNotices + 1] = { text = text, color = color, heading = heading }
    return
  end
  state.notice = text
  state.noticeColor = color
  state.noticeHeading = heading
  noticeTimer = os.startTimer(NOTICE_SECONDS)
end

-- Fresh results for one player only, for the query the terminal reports for them.
local function refreshPlayer(player)
  local query = ""
  local ok, viewers = pcall(terminal.getViewers)
  if ok and type(viewers) == "table" then
    for _, viewer in ipairs(viewers) do
      if viewer.player == player then
        query = viewer.query or ""
      end
    end
  end
  sendResults(player, query)
  updateStatus()
end

local function togglePin(player, key)
  if type(player) ~= "string" or type(key) ~= "string" or key == "" or #key > MAX_ITEM_ID then
    return
  end
  local list = pins[player] or {}
  for position, pinned in ipairs(list) do
    if pinned == key then
      table.remove(list, position)
      pins[player] = #list > 0 and list or nil
      savePins()
      showNotice("Unpinned " .. prettyName(key), nil, "Pins")
      refreshPlayer(player)
      return
    end
  end

  if #list >= storage.MAX_PINS then
    showNotice(string.format("Pins full (%d): unpin one first", storage.MAX_PINS), nil, "Pins")
    updateStatus()
    return
  end
  list[#list + 1] = key
  pins[player] = list
  savePins()
  showNotice("Pinned " .. prettyName(key), nil, "Pins")
  refreshPlayer(player)
end

-- Takes up to `wanted` of key into the output slots, never what is reserved. Returns covered, moved.
-- covered is how much of the request the stock accounted for: what was asked of storage, even when the
-- output slots could not hold all of it (that rest stays in storage), but only what storage really gave
-- when it came up short ("stock": the index was stale), so the shortfall hook is asked for that too.
local function sameSteps(a, b)
  if type(a) ~= "table" or #a ~= #b then return false end
  for i = 1, #b do
    if a[i] ~= b[i] then return false end
  end
  return true
end

-- terminal.promptAmount with the configured step buttons (options.steps, when given, wins). A
-- promptSteps the terminal refuses is reported once on the computer and replaced by the default steps.
-- Raises what the terminal raises otherwise; extensions get this as api.promptAmount.
local function promptAmount(player, key, default, options)
  local opts = copy(options or {})
  local configured = opts.steps == nil
  if configured then opts.steps = settings.promptSteps end
  local ok, result = pcall(terminal.promptAmount, player, key, default, opts)
  if not ok and configured and not sameSteps(settings.promptSteps, DEFAULTS.promptSteps) then
    print("promptSteps refused (" .. tostring(result) .. "); using the default steps")
    settings.promptSteps = copy(DEFAULTS.promptSteps)
    opts.steps = settings.promptSteps
    ok, result = pcall(terminal.promptAmount, player, key, default, opts)
  end
  if not ok then error(result, 0) end
  return result
end

local function takeItems(key, wanted)
  local available = storage.count(index, key) - reservedTotal(key)
  local asked = math.min(wanted, available)
  if asked <= 0 then
    return 0, 0
  end

  local moved, reason = storage.take(index, key, asked, terminalName, FIRST_OUTPUT_SLOT)
  state.outputFull = reason == "full"
  if moved > 0 then
    afterChange()
  else
    updateStatus()
  end
  if reason == "stock" then
    return moved, moved
  end
  return asked, moved
end

local function onClick(player, key, button, shift)
  if type(key) ~= "string" then
    return
  end
  if key == BACK_KEY then
    if not isMenuKey(views[player]) then -- an extension view has its own way out
      views[player] = nil
      refreshPlayer(player)
    end
    return
  end
  if isMenuKey(key) then
    first("menuClick", player, key, button, shift) -- "@" keys are never item ids
    return
  end
  if views[player] then
    -- Inside a folder only its variant tiles (id@nbt, plain stack id@) count. A bare id is a click
    -- from before the detail view was applied; it would withdraw an arbitrary variant.
    local id, nbt = storage.parseKey(key)
    if id ~= views[player] or nbt == nil then
      return
    end
  end
  if button == ONE_BUTTON and shift == true then
    togglePin(player, (storage.parseKey(key))) -- pins are per item id, also from a variant tile
    return
  end
  if first("itemClick", player, key, button, shift) or button == MIDDLE_BUTTON then
    return
  end

  -- In the main view a tile with several variants is a folder: open it. Inside a folder every
  -- tile is one variant (a plain stack's key is id@, see plainKey), so clicks withdraw.
  if not views[player] then
    local list = index.variants[key]
    if list and #list >= 2 then
      views[player] = key
      refreshPlayer(player)
      return
    end
  end

  -- Shift+left asks how many (the answer arrives as terminal_request), left takes a stack, right one.
  -- A left click on a tile with nothing stocked (a craftable tile) asks too: there is no stack to take.
  if button == STACK_BUTTON and (shift == true or storage.count(index, key) == 0) then
    local default = math.max(1, math.min(MAX_PROMPT_AMOUNT, storage.stackSize(index, key)))
    local ok, opened = pcall(promptAmount, player, key, default, { confirm = PROMPT_CONFIRM })
    if not ok or opened == false then
      showNotice("Cannot ask an amount for this item", colors.orange, "Take")
      updateStatus()
    end
    return
  end
  local wanted
  if button == STACK_BUTTON then
    wanted = storage.stackSize(index, key)
  elseif button == ONE_BUTTON then
    wanted = 1
  else
    return
  end
  takeItems(key, wanted)
end

-- The shortfall hook: true when an extension queued the craft; else false, the first reason given
-- (a string) by an extension that refused, and the most any of them said it could make (0 to missing - 1).
-- `opts` (nil for terminal takes, { station = id } for station deliveries) is passed on to the hook.
local function askShortfall(player, key, missing, opts)
  local reason, could = nil, 0
  for _, ext in ipairs(exts) do
    local queued, why, possible
    if opts == nil then
      queued, why, possible = callExt(ext, "shortfall", player, key, missing)
    else
      queued, why, possible = callExt(ext, "shortfall", player, key, missing, opts)
    end
    if queued then
      return true
    end
    if reason == nil and type(why) == "string" and why ~= "" then
      reason = why
    end
    if type(possible) == "number" and possible == possible then
      could = math.max(could, math.min(missing - 1, math.floor(possible)))
    end
  end
  return false, reason, could
end

-- The answer of the amount prompt for an item key: take what the stock holds (less what queued
-- crafts reserved) and ask the extensions to make the rest. "@" keys belong to the extensions.
local function onRequest(player, key, amount)
  if type(player) ~= "string" or type(key) ~= "string" or key == "" or isMenuKey(key)
      or type(amount) ~= "number" or amount ~= math.floor(amount) or amount < 1 or amount > MAX_PROMPT_AMOUNT then
    return
  end
  local covered, moved = takeItems(key, amount)
  local missing = amount - covered
  if missing > 0 then
    local queued, reason, could = askShortfall(player, key, missing)
    if not queued then
      -- The count, then the reason on its own line. With full output slots the stock was not what fell
      -- short: say what stayed in storage ("Output full" is the status line's own).
      local text = string.format("Only %d available", moved + could)
      if covered > moved then
        text = string.format("%d left in storage", covered - moved)
      end
      showNotice(reason and (text .. "\n" .. reason) or text, colors.orange, "Not enough items")
      updateStatus()
    end
  end
end

-- The one entry point that moves items after a player's Yes: to the terminal (no station) or into a station.
-- Returns { moved, asked, queued, missing, text }; what the stock cannot cover goes to the shortfall hook.
local function deliver(key, count, stationId)
  local result = { moved = 0, asked = count, queued = false, missing = 0, text = "" }
  if index == nil or type(key) ~= "string" or key == "" or isMenuKey(key) or type(count) ~= "number"
      or count ~= math.floor(count) or count < 1 or count > MAX_PROMPT_AMOUNT then
    result.text = "Nothing to move"
    return result
  end
  local stations = stationsExt.mod
  local stockPart, moved_full, pushWhy, pushCode = 0, false, nil, nil
  if stationId == nil then
    local covered, moved = takeItems(key, count)
    result.moved, stockPart = moved, covered
    result.missing = count - covered
    moved_full = moved < covered
  else
    if type(stationId) ~= "number" or not stations.find(stationId) then
      result.text = "No such station"
      return result
    end
    if not stationsStore.isPlainKey(key) then
      result.text = "Only plain items can be pushed"
      return result
    end
    if stations.importsKey(stationId, key) then
      result.text = "That station imports this item"
      return result
    end
    local available = storage.count(index, key) - reservedTotal(key)
    stockPart = math.min(count, math.max(0, available))
    if stockPart > 0 then
      result.moved, pushWhy, pushCode = stations.pushTo(stationId, key, stockPart)
      if pushCode == "stock" then
        stockPart = result.moved -- the index was stale: storage really held less
      end
    else
      local can, why, code = stations.canReceive(stationId)
      if not can then
        pushWhy, pushCode = why, code
      end
    end
    result.missing = count - stockPart
  end
  -- A station that cannot take items (full, gone, being emptied, refusing) gets no craft: the result
  -- would have nowhere to go. "stock" and "partial" are about the stock or a bounded push, not the station.
  local blocked = pushCode ~= nil and pushCode ~= "stock" and pushCode ~= "partial"
  local text = string.format("Moved %d of %d", result.moved, count)
  if stationId == nil then
    if moved_full then
      text = text .. ": output full"
    end
  elseif blocked then
    if pushCode == "capacity" then
      text = text .. ": station full"
    elseif pushWhy then
      text = text .. ": " .. pushWhy -- not about capacity: say what pushTo said
    end
  elseif pushCode == "stock" and result.moved < count and pushWhy then
    text = text .. ": " .. pushWhy
  end
  if result.missing > 0 then
    if blocked then
      text = text .. "; no craft queued"
    else
      local queued, reason = askShortfall("@steward", key, result.missing, stationId and { station = stationId } or nil)
      result.queued = queued
      if queued then
        text = text .. "; crafting " .. result.missing
        if settings.craftingPaused == true then text = text .. " (crafting is paused)" end
      elseif reason then
        text = text .. "; " .. reason
      end
    end
  end
  result.text = text
  return result
end

local function onEvent(event, a, b, c, d, e, f, g)
  if first("event", event, a, b, c, d, e, f, g) then
    return
  end

  if event == "timer" then
    if a == statusTimer then
      state.outputFull = false
      each("tick", os.epoch("utc") / 1000)
      updateStatus()
      statusTimer = os.startTimer(settings.statusSeconds)
    elseif a == noticeTimer then
      state.notice = nil
      state.noticeHeading = nil
      updateStatus()
    end
    return
  end

  if event == "rednet_message" then
    if remoteBase then
      remoteBase:onMessage(a, b, c)
    end
    return
  end

  if a ~= terminalName then
    return
  end

  if event == "terminal_open" then
    -- Answer the remote first: the screen is already open, and a scan of a large network must
    -- not delay the reply past the storage program's timeout.
    if remoteBase then
      remoteBase:onOpen(b, c)
    end
    remoteViewers[b] = c == true or nil -- true when opened with an access card from out of reach
    reindex()
  elseif event == "terminal_open_failed" then
    if remoteBase then
      remoteBase:onOpenFailed(b, c)
    end
  elseif event == "terminal_close" then
    remoteViewers[b] = nil
  elseif event == "terminal_search" then
    if not isMenuKey(views[b]) then
      views[b] = nil
    end
    sendResults(b, c or "")
    updateStatus()
  elseif event == "terminal_click" then
    onClick(b, c, d, e)
  elseif event == "terminal_request" then
    onRequest(b, c, d)
  elseif event == "terminal_deposit" then
    if storage.deposit(index, terminalName, terminal) > 0 then
      afterChange()
    end
  end
end

-- Two coroutines so no player input is lost. The puller only collects events; peripheral calls
-- (pushItems, pullItems, list) yield, and events that arrive meanwhile wait in the queue
-- instead of being dropped. The worker takes them off the queue one by one.
--
-- Overflow policy: the queue holds at most MAX_QUEUE events. Timers, the stop marker and the
-- extensions' own events are always kept (a dropped timer would end the status refresh or the
-- notice expiry for good). A new terminal_search replaces the same player's search that is still
-- waiting, since only the latest query matters; other events are dropped only when the queue is full.
local function push(item)
  queueTail = queueTail + 1
  queue[queueTail] = item
  os.queueEvent(WAKE)
end

local function puller()
  while true do
    local event, a, b, c, d, e, f, g = os.pullEventRaw()
    if event == "terminate" then
      terminateCount = terminateCount + 1
      push(STOP)
    elseif event == "peripheral" or event == "peripheral_detach" then
      push({ event, a })
    elseif event == "timer" then
      push({ event, a })
    elseif extEvents[event] then
      push({ event, a, b, c, d, e, f, g })
    elseif event == "rednet_message" then
      if c == remote.PROTOCOL and queueTail - queueHead < MAX_QUEUE then
        push({ event, a, b, c })
      end
    elseif string.sub(event, 1, 9) == "terminal_" then
      if event == "terminal_search" and pendingSearch[tostring(a) .. "\0" .. tostring(b)] then
        pendingSearch[tostring(a) .. "\0" .. tostring(b)][4] = c
      elseif event == "terminal_deposit" and pendingDeposit[tostring(a) .. "\0" .. tostring(b)] then
        -- A deposit pass still waiting takes whatever is in the slots when it runs: one is enough.
      elseif queueTail - queueHead < MAX_QUEUE then
        local item = { event, a, b, c, d, e, f, g }
        if event == "terminal_search" then
          pendingSearch[tostring(a) .. "\0" .. tostring(b)] = item
        elseif event == "terminal_deposit" then
          pendingDeposit[tostring(a) .. "\0" .. tostring(b)] = true
        end
        push(item)
      end
    end
  end
end

local function worker()
  while true do
    while queueHead > queueTail do
      os.pullEventRaw(WAKE)
    end
    local item = queue[queueHead]
    queue[queueHead] = nil
    queueHead = queueHead + 1
    if item == STOP then
      -- With work running, the first Ctrl+T lets it finish; the second one stops at once.
      if anyBusy() and terminateCount < 2 then
        print("Finishing work, press Ctrl+T again to stop now")
        while anyBusy() and terminateCount < 2 do
          os.pullEventRaw()
        end
      end
      return
    end
    if item[1] == "terminal_search" then
      pendingSearch[tostring(item[2]) .. "\0" .. tostring(item[3])] = nil
    elseif item[1] == "terminal_deposit" then
      pendingDeposit[tostring(item[2]) .. "\0" .. tostring(item[3])] = nil -- a deposit that arrives from now on queues another pass
    end
    handling = true
    local ok, err = pcall(onEvent, item[1], item[2], item[3], item[4], item[5], item[6], item[7], item[8])
    handling = false
    pcall(commandsExt.mod.checkRestart) -- a restart asked while busy goes now that this event is done
    if not ok then
      if tostring(err):match("Terminated$") then
        error(err, 0) -- a terminate raised inside a hook ends the demo, as it would end any program
      end
      print("Error: " .. tostring(err))
    end
  end
end

-- Runs a task without terminate events: the worker decides when to stop, so a first Ctrl+T can let
-- running work finish. A failed task disables its extension, if any, and then idles.
local function taskRunner(task, ext)
  return function()
    local co = coroutine.create(task)
    local ok, filter = coroutine.resume(co)
    while ok and (not ext or not ext.disabled) and coroutine.status(co) ~= "dead" do
      local event = table.pack(os.pullEventRaw())
      if event[1] ~= "terminate" and (filter == nil or filter == event[1]) then
        ok, filter = coroutine.resume(co, unpack(event, 1, event.n))
      end
    end
    if not ok then
      if ext then
        disable(ext, filter)
      else
        print("Task stopped: " .. tostring(filter)) -- never silent: a dead task would leave its feature dead
      end
    end
    while true do -- returning would end parallel.waitForAny, and with it the whole program
      os.pullEventRaw("storage_demo_idle")
    end
  end
end

local function noSpare()
  return 0
end

-- A built-in module that cannot be loaded (a half-finished update) ends the start with one clear line,
-- not a stack trace: the player runs `vault update`.
local function requireBuiltin(name)
  local ok, module = pcall(require, "vault." .. name)
  if not ok then
    error("vault: " .. name .. " module failed to load: " .. string.match(tostring(module), "^[^\r\n]*")
      .. "; run `vault update`", 0)
  end
  return module
end

local function reset(extensions)
  defaults = copy(DEFAULTS)
  state = { outputFull = false, truncated = nil, notice = nil, noticeColor = nil, noticeHeading = nil, progress = nil }
  pins, views, remoteViewers, extEvents = {}, {}, {}, {}
  queue, queueHead, queueTail, pendingSearch, pendingDeposit, terminateCount = {}, 1, 0, {}, {}, 0
  remoteBase = nil
  exts = loadExtensions(extensions)
  -- The built-in stock extension always runs first, then the stations one and the remote commands one, ahead of the given ones.
  stockExt = loadExtensions({ requireBuiltin("stock") })[1]
  stationsExt = loadExtensions({ requireBuiltin("stations") })[1]
  commandsExt = loadExtensions({ requireBuiltin("commands") })[1]
  table.insert(exts, 1, commandsExt)
  table.insert(exts, 1, stationsExt)
  table.insert(exts, 1, stockExt)
  excludedNoted, changes = {}, 0
  index = nil
  spare = noSpare
end

local function main()
  settings = loadSettings()
  -- A hand-edited config may hold "30" as a string.
  settings.statusSeconds = tonumber(settings.statusSeconds)
  if settings.statusSeconds == nil or settings.statusSeconds < 1 then
    settings.statusSeconds = DEFAULTS.statusSeconds
  end

  terminalName = findTerminalName(settings.terminal)
  terminal = terminalName and peripheral.wrap(terminalName) or nil
  if type(terminal) ~= "table" or type(terminal.setResults) ~= "function" then
    print("No storage_terminal peripheral found.")
    print("Connect it to a wired modem, or set terminal in " .. CONFIG_PATH)
    return
  end

  -- A hand-edited config may hold "10" as a string; anything else is left for the terminal to check.
  if type(settings.promptSteps) == "table" then
    for i, step in ipairs(settings.promptSteps) do
      settings.promptSteps[i] = tonumber(step) or step
    end
  end

  if type(terminal.setTheme) == "function" then -- older terminals have no themes
    local okTheme, themeErr = pcall(terminal.setTheme, settings.theme)
    if not okTheme then
      print("theme refused (" .. tostring(themeErr) .. "); using " .. DEFAULTS.theme)
      pcall(terminal.setTheme, DEFAULTS.theme)
    end
  end

  statusScale = tonumber(settings.statusScale)
  if statusScale ~= 0.5 and statusScale ~= 0.75 and statusScale ~= 1 then
    print("statusScale must be 0.5, 0.75 or 1; using " .. DEFAULTS.statusScale)
    statusScale = DEFAULTS.statusScale
  end
  pins = loadPins()

  -- An error in the stock extension's spare function must not reach the crafter: nothing is spare then.
  local function safeSpare(plainKey)
    local ok, count = pcall(spare, plainKey)
    if not ok then
      print("Stock spare function failed: " .. tostring(count))
      return 0
    end
    count = tonumber(count)
    if count == nil or count ~= count or count == math.huge or count < 0 then
      return 0
    end
    return math.floor(count)
  end

  -- Hooks that need the index (progress, refreshAll, refreshPlayer, updateStatus) are quiet no-ops before
  -- the first scan, so a prepare hook that calls one is not disabled for it.
  local function afterScan(fn)
    return function(...)
      if index ~= nil then return fn(...) end
    end
  end

  -- The presence text: the label, plus the one-line note an extension gave (the crafter says "crafting paused").
  local presenceInstance, presenceNote
  local function publishPresence()
    if not presenceInstance then return end
    local label = os.getComputerLabel() or "Storage"
    pcall(function()
      presenceInstance:set({ state = "ok", code = "serving", text = presenceNote and (label .. ": " .. presenceNote) or label })
    end)
  end

  -- What the stations (and other extensions) still want from storage, summed; see api.demand below.
  local function demandTotals()
    local total = {}
    for _, answer in ipairs(each("demand")) do
      if type(answer[1]) == "table" then
        for key, amount in pairs(answer[1]) do
          if stationsStore.isPlainKey(key) and type(amount) == "number" and amount > 0 and amount < math.huge then
            local whole = math.floor(amount) -- whole items only: a fraction never reaches restock
            if whole >= 1 then
              total[key] = math.min(DEMAND_MAX, (total[key] or 0) + whole)
            end
          end
        end
      end
    end
    return total
  end

  -- The spare function handed to extensions' restock hooks: spare(key) minus what the stations are still
  -- owed of it, so a restock never eats stock a station is waiting for. api.spare itself stays without the
  -- demand: the stations divide the spare stock with it, and their own demand must not count against them.
  -- Demand is asked once per restock call, at the first spare lookup.
  local function restockSpareFn()
    local owed
    return function(plainKey)
      local count = safeSpare(plainKey)
      if count == 0 then return 0 end
      if owed == nil then
        local ok, total = pcall(demandTotals)
        if not ok then
          -- A terminate is the program's, not a failure; any other error fails closed: nothing is spare.
          if tostring(total):match("Terminated$") then
            error(total, 0)
          end
          print("Station demand failed: " .. tostring(total))
          owed = false
        else
          owed = total
        end
      end
      if owed == false then return 0 end
      return math.max(0, count - (owed[plainKey] or 0))
    end
  end

  local api = {
    getIndex = function() return index end,
    -- A short note (or nil) shown after the label in the presence text; the state stays ok and the code
    -- serving, since storage still serves. Safe at any time; it takes effect once the presence runs.
    setPresenceNote = function(note)
      note = type(note) == "string" and note ~= "" and note or nil
      if note == presenceNote then return end
      presenceNote = note
      publishPresence()
    end,
    rescan = function()
      reindex()
      return index
    end,
    terminal = terminal, terminalName = terminalName, settings = settings,
    -- Saves api.settings to /.storage_demo.dat (atomic) -> ok, reason. Extensions never write the file.
    saveSettings = saveSettings,
    -- How long the stock keeper rests an item after a failed restock; extensions that remember a failure
    -- (the crafter's) use the same span.
    restockBackoffSeconds = require("vault.stock_keeper").BACKOFF_SECONDS,
    promptAmount = promptAmount,
    notify = showNotice,
    progress = afterScan(function(text, fraction)
      state.progress = text and { text = text, fraction = fraction } or nil
      updateStatus()
    end),
    afterChange = afterChange,
    refreshPlayer = afterScan(refreshPlayer),
    refreshAll = afterScan(refreshAll),
    updateStatus = afterScan(updateStatus),
    -- Another extension's setView ends the view the stations extension (or any other with a "view" hook)
    -- kept for the player: hook view(player, oldKey, newKey), asked once when the key really changes.
    setView = function(player, viewKey)
      local old = views[player]
      views[player] = viewKey
      if old ~= viewKey then
        each("view", player, old, viewKey)
      end
    end,
    -- How many of the item the extensions hold back (queued crafts); the stock extension keeps spare stock by it.
    reserved = reservedTotal,
    isRemote = function(player) return remoteViewers[player] == true end,
    -- The stock extension registers fn(plainKey) -> how many of the item are spare (not reserved).
    setSpare = function(fn)
      if type(fn) == "function" then spare = fn end
    end,
    -- Asks every enabled extension except the stock one (the caller) to make `missing` of `key`:
    -- returns the first amount made (> 0), else 0 and the first reason an extension gave.
    restock = function(key, missing)
      local reason
      local restockSpare = restockSpareFn()
      for _, ext in ipairs(exts) do
        if ext ~= stockExt then
          local made, why = callExt(ext, "restock", key, missing, restockSpare)
          if type(made) == "number" and made > 0 then
            return made
          end
          if reason == nil and type(why) == "string" then
            reason = why
          end
        end
      end
      return 0, reason
    end,
    -- How many of the item are spare (not reserved, not held back for a stock target): 0 when the stock
    -- extension's function fails.
    spare = safeSpare,
    -- What the extensions want kept in stock, summed: { [plainKey] = n } from every enabled extension's
    -- demand hook; an answer that is not a table, a key that is not a plain item key (id plus "@", at most
    -- storage.MAX_KEY long) and an amount that is not a
    -- positive finite number are ignored; each amount is floored to whole items (below 1: dropped); each sum is
    -- capped at DEMAND_MAX.
    demand = demandTotals,
    -- How many changes vault itself has made to the chests (every afterChange): lets an extension tell its
    -- own moves from other changes between two looks.
    changeCount = function() return changes end,
    -- True while any extension reports busy (a craft is running).
    busy = busyNow,
    -- True while a net_lib restart waits for a safe point (the stock keeper then asks for no new restocks).
    restartPending = function() return commandsExt.mod.restartPending() end,
    -- Moves items after a player's Yes: see deliver.
    deliver = tracked(deliver),
    -- The stations module's functions: find (id or name), list, importsKey, pushTo, canReceive, setKeepRule.
    stations = function()
      local mod = stationsExt.mod
      return {
        find = mod.find, list = mod.list, importsKey = mod.importsKey, pushTo = tracked(mod.pushTo),
        canReceive = mod.canReceive, setKeepRule = tracked(mod.setKeepRule),
      }
    end,
  }
  -- Each extension gets its own api table: the shared functions through __index, and its own setExcluded,
  -- which replaces only that extension's list of inventories that are not storage (an array of peripheral
  -- names; anything else in it is ignored). The lists are unioned in chestNames, and an extension cannot
  -- un-exclude another's names. A change takes effect at the next scan: call afterChange or rescan.
  for _, ext in ipairs(exts) do
    ext.api = setmetatable({
      setExcluded = function(names)
        local set = {}
        for _, name in ipairs(type(names) == "table" and names or {}) do
          if type(name) == "string" then set[name] = true end
        end
        ext.excluded = set
      end,
    }, { __index = api, __newindex = api }) -- writes go to the shared table, as with one shared api before
  end
  -- prepare runs before the first scan, so an extension can say which inventories are not storage. Safe
  -- to call there: setExcluded, rescan, notify, settings, demand, spare, busy, changeCount. getIndex is
  -- nil, and progress, refreshAll, refreshPlayer and updateStatus do nothing until the first scan has run.
  for _, ext in ipairs(exts) do
    callExt(ext, "prepare", ext.api)
  end
  reindex()
  print("Terminal: " .. terminalName)
  print("Chests: " .. #index.names)

  local tasks = { puller, worker }
  -- The status has one notice slot: what several extensions say at start is joined into one notice (lines in
  -- extension order, the first color given, the headings joined), so none overwrites another.
  initNotices = {}
  for _, ext in ipairs(exts) do
    callExt(ext, "init", ext.api)
    if not ext.disabled then
      for _, name in ipairs(ext.mod.events or {}) do
        extEvents[name] = true
      end
      if ext.mod.task ~= nil then
        tasks[#tasks + 1] = taskRunner(ext.mod.task, ext)
      end
    end
  end

  local pending = initNotices
  initNotices = nil
  if #pending > 0 then
    local texts, headings, seen, color = {}, {}, {}, nil
    for _, item in ipairs(pending) do
      texts[#texts + 1] = tostring(item.text)
      color = color or item.color
      if item.heading ~= nil and not seen[item.heading] then
        seen[item.heading] = true
        headings[#headings + 1] = tostring(item.heading)
      end
    end
    showNotice(table.concat(texts, "\n"), color, #headings > 0 and table.concat(headings, ", ") or nil)
  end

  if remote.startBase(peripheral, rednet, "storage_" .. os.getComputerID()) then
    remoteBase = remote.newBase(terminal, rednet)
    print("Remote access: on (" .. remote.PROTOCOL .. ")")
  else
    print("Remote access: off (no wireless modem)")
  end
  local hasPresence, presenceLib = pcall(require, "net_lib.presence")
  if not hasPresence then
    print("net_lib is missing: run `install vault` once more")
  end
  print("Press Ctrl+T to stop.")
  -- Players may already have the screen open (the demo was restarted): answer them now.
  refreshAll()
  statusTimer = os.startTimer(settings.statusSeconds)

  local p
  if hasPresence then
    -- Presence shares rednet with the wireless access-card relay.
    local made, instance = pcall(function() return presenceLib.new({ program = "vault", modems = "wireless" }) end)
    if made then p = instance end
  end
  if p then
    presenceInstance = p
    publishPresence()
    tasks[#tasks + 1] = taskRunner(function() p:run() end)
  end

  -- net_lib commands: the built-in restart plus every enabled extension's `commands()` table. Without
  -- net_lib.command (an old install) vault runs without them.
  local handlerTables = {}
  for _, ext in ipairs(exts) do
    local list = callExt(ext, "commands")
    if type(list) == "table" then
      handlerTables[#handlerTables + 1] = { name = ext.name, handlers = list }
    end
  end
  local started, startedWhy = commandsExt.mod.start({
    api = commandsExt.api, tables = handlerTables, presence = p,
    -- A safe point to reboot: the worker is between events and no extension reports work (a craft job).
    idle = function() return not handling and not busyNow() end,
    reboot = function() os.reboot() end,
  })
  if started then
    tasks[#tasks + 1] = taskRunner(commandsExt.mod.run)
  elseif startedWhy then
    print(startedWhy)
  end

  local ok, err = pcall(parallel.waitForAny, unpack(tasks))
  pcall(commandsExt.mod.stop) -- a waiting pair request hears "timeout"
  -- The worker returns after its queued stop. A hook can also raise Terminated during the wait.
  if p and (ok or tostring(err):match("Terminated$")) then
    pcall(function() p:stop() end)
  end
  if not ok then error(err, 0) end
end

-- extensions: array of extension tables (see help storage_terminal); missing or broken ones are
-- reported and skipped.
function M.run(extensions)
  local started, startErr = pcall(reset, extensions)
  if not started then
    print(tostring(startErr)) -- one line, once; no crash loop
    return
  end
  local ok, err = pcall(main)
  if not ok and not tostring(err):match("Terminated$") then
    print("Error: " .. tostring(err))
  end
end

return M
