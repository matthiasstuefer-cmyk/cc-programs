-- The body of the vault program: the ROM storage_demo (search, take, deposit, folders, the
-- wireless relay) grown up with per-player pins, a config file (/.storage_demo.dat, the name the
-- demo had before the split), themes, promptSteps and extension hooks. Extensions add features
-- through optional hooks: see "Extending vault" in help storage_terminal.
-- The ROM demo (cc_storage_terminal.demo) is the small reference without these.
local storage = require("cc_storage_terminal.storage_index")
local remote = require("cc_storage_terminal.remote")

local M = {}

local CONFIG_PATH = "/.storage_demo.dat"
local FIRST_OUTPUT_SLOT = 10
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
local NOTICE_SECONDS = 10
local MAX_QUEUE = 512
local WAKE = "storage_demo_wake"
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
local exts -- { { mod, name, disabled }, ... }
local extEvents -- { [eventName] = true } forwarded to the extensions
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

local function loadSettings()
  if not fs.exists(CONFIG_PATH) then
    local handle = fs.open(CONFIG_PATH, "w")
    if handle then
      handle.write(textutils.serialize(defaults))
      handle.close()
    end
    return copy(defaults)
  end

  local handle = fs.open(CONFIG_PATH, "r")
  if not handle then
    return copy(defaults)
  end
  local text = handle.readAll()
  handle.close()
  local ok, data = pcall(textutils.unserialize, text)
  return merge(defaults, ok and data or nil)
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

local function chestNames()
  if type(settings.chests) == "table" and #settings.chests > 0 then
    return settings.chests
  end

  local names = {}
  for _, name in ipairs(peripheral.getNames()) do
    if name ~= terminalName and peripheral.hasType(name, "inventory") then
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
-- never cut off: when the panel is too short, status lines give way from the bottom up.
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
  while used > height and #entries > 0 do
    used = used - entryLines(entries[#entries])
    entries[#entries] = nil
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
      entries[#entries + 1] = entry
    end
  end
  entries = withNotice(entries)
  -- The panel-wide scale is applied here: the terminal has only per-entry scales.
  for _, entry in ipairs(entries) do
    entry.scale = entry.scale or statusScale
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

-- The search result for one viewer: the player's pins first, then stock, then what the extensions
-- add. The list never exceeds the 1024 entry limit. A player inside a folder gets that folder's
-- detail view instead (a folder with no variants left is closed); inside an extension view the
-- extension answers (a view nobody renders is closed).
local function sendResults(player, query)
  local viewId = views[player]
  if isMenuKey(viewId) then
    if first("render", player, viewId) then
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
  if anyPinned then
    groups = withPinHeading(entries, groups, pinned)
  end

  local ok, err = pcall(terminal.setResults, player, entries, groups)
  if not ok then
    print("setResults failed: " .. tostring(err))
    return
  end
  if total > #entries then
    state.truncated = { shown = #entries, total = total }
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
  reindex()
  if not anyBusy() then
    state.progress = nil
  end
  refreshAll()
end

-- A short-lived notice: `text` (a "\n" starts a new line) under `heading`, a few words saying what
-- it is about; without one the heading is "Error" for an orange notice, else "Info".
local function showNotice(text, color, heading)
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
local function askShortfall(player, key, missing)
  local reason, could = nil, 0
  for _, ext in ipairs(exts) do
    local queued, why, possible = callExt(ext, "shortfall", player, key, missing)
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
    local ok, err = pcall(onEvent, item[1], item[2], item[3], item[4], item[5], item[6], item[7], item[8])
    if not ok then
      if tostring(err):match("Terminated$") then
        error(err, 0) -- a terminate raised inside a hook ends the demo, as it would end any program
      end
      print("Error: " .. tostring(err))
    end
  end
end

-- Runs an extension's task without terminate events: the worker decides when to stop, so a first
-- Ctrl+T can let running work finish. A task that fails disables its extension and then idles.
local function taskRunner(ext)
  return function()
    local co = coroutine.create(ext.mod.task)
    local ok, filter = coroutine.resume(co)
    while ok and not ext.disabled and coroutine.status(co) ~= "dead" do
      local event = table.pack(os.pullEventRaw())
      if event[1] ~= "terminate" and (filter == nil or filter == event[1]) then
        ok, filter = coroutine.resume(co, unpack(event, 1, event.n))
      end
    end
    if not ok then
      disable(ext, filter)
    end
    while true do -- returning would end parallel.waitForAny, and with it the whole program
      os.pullEventRaw("storage_demo_idle")
    end
  end
end

local function reset(extensions)
  defaults = copy(DEFAULTS)
  state = { outputFull = false, truncated = nil, notice = nil, noticeColor = nil, noticeHeading = nil, progress = nil }
  pins, views, remoteViewers, extEvents = {}, {}, {}, {}
  queue, queueHead, queueTail, pendingSearch, pendingDeposit, terminateCount = {}, 1, 0, {}, {}, 0
  remoteBase = nil
  exts = loadExtensions(extensions)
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
  reindex()
  print("Terminal: " .. terminalName)
  print("Chests: " .. #index.names)

  local api = {
    getIndex = function() return index end,
    rescan = function()
      reindex()
      return index
    end,
    terminal = terminal, terminalName = terminalName, settings = settings,
    promptAmount = promptAmount,
    notify = showNotice,
    progress = function(text, fraction)
      state.progress = text and { text = text, fraction = fraction } or nil
      updateStatus()
    end,
    afterChange = afterChange,
    refreshPlayer = refreshPlayer,
    refreshAll = refreshAll,
    updateStatus = updateStatus,
    setView = function(player, viewKey) views[player] = viewKey end,
    isRemote = function(player) return remoteViewers[player] == true end,
  }
  local tasks = { puller, worker }
  for _, ext in ipairs(exts) do
    callExt(ext, "init", api)
    if not ext.disabled then
      for _, name in ipairs(ext.mod.events or {}) do
        extEvents[name] = true
      end
      if ext.mod.task ~= nil then
        tasks[#tasks + 1] = taskRunner(ext)
      end
    end
  end

  if remote.startBase(peripheral, rednet, "storage_" .. os.getComputerID()) then
    remoteBase = remote.newBase(terminal, rednet)
    print("Remote access: on (" .. remote.PROTOCOL .. ")")
  else
    print("Remote access: off (no wireless modem)")
  end
  print("Press Ctrl+T to stop.")
  -- Players may already have the screen open (the demo was restarted): answer them now.
  refreshAll()
  statusTimer = os.startTimer(settings.statusSeconds)

  parallel.waitForAny(unpack(tasks))
end

-- extensions: array of extension tables (see help storage_terminal); missing or broken ones are
-- reported and skipped.
function M.run(extensions)
  reset(extensions)
  local ok, err = pcall(main)
  if not ok and not tostring(err):match("Terminated$") then
    print("Error: " .. tostring(err))
  end
end

return M
