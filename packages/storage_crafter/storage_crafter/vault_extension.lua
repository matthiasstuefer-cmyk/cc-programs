-- Crafting for vault: crafting turtles on the wired network craft the taught
-- recipes (see storage_crafter); one player at a time lays a recipe out in the deposit slots and
-- presses Learn. Asking vault's amount prompt for more than storage holds crafts the rest (vault's
-- `shortfall` hook); an item you can craft but have none of shows as a craftable tile. The
-- recipe viewer's "+" asks how many to craft under an "@craft:" key. It is part of the
-- storage_crafter package: vault finds this file (storage_crafter/vault_extension.lua) beside its
-- own folder and loads it through its extension hooks.
local storage = require("cc_storage_terminal.storage_index")
local recipes = require("storage_crafter.recipes")
local crafter = require("storage_crafter.crafter")
local planner = require("storage_crafter.craft_planner")
local jobs = require("storage_crafter.craft_jobs")
local teaching = require("storage_crafter.craft_teach")
local layouts = require("storage_crafter.craft_layout")

-- Short enough for the status panel (23 cells at vault's default scale).
local NO_CRAFTER = "No crafter online"

-- Button numbers are CC's own (mouse_click): 1 left, 2 right, 3 middle.
local STACK_BUTTON = 1
local MIDDLE_BUTTON = 3
local CRAFT_PREFIX = "@craft:" -- prompt keys of this extension; item keys belong to vault
local PROMPT_CONFIRM = "Order"
local TEACH_KEY = "@teach"
local LEARN_KEY = "@learn"
local DONE_KEY = "@done"
local RECIPE_PREFIX = "@recipe:"
local TEACH_VIEW = "@teach" -- the view key while teaching; "@" ids are never item ids, so never a folder
local MIN_TEACH_SECONDS = 30
local REDISCOVER_EVENT = "storage_crafter_rediscover"
local PAUSE_EVENT = "storage_crafter_pause_changed" -- queued by a pause / resume command; the worker redraws the status
-- A restock round (several targets in one tick) looks for a missing crafter once, not per target: a search
-- asks every turtle and waits up to a second for each. Player clicks and peripheral events always search.
local REDISCOVER_WINDOW_SECONDS = 5

local M = {}

-- crafters: list of crafting turtle peripheral names, empty = every turtle on the network.
-- craftingPaused: true while the net_lib command pause_crafting is in force (saved by vault's api.saveSettings):
-- queued crafts wait, a running one finishes.
M.name = "crafting"
M.defaults = { crafters = {}, teachTimeoutSeconds = 300, craftingPaused = false }
M.events = { REDISCOVER_EVENT, PAUSE_EVENT }

local api
local book -- the taught recipes (storage_crafter.recipes)
local crafters = {} -- crafter records; the job runner reads this same array, so it is refreshed in place
local runner -- craft job runner
local net -- rednet, once a wired modem is open
local nextId
local craftTypesOnline -- last state given to terminal.setCraftTypes (nil = never set)
local rediscoverPending = false
local rediscoverQueued = false
local restockFailures = {} -- [key] = { message, at } of the last failed restock job, until the next restock reports it
local searchFailedAt -- seconds when the last search found no crafter online
local teach -- teaching state (storage_crafter.craft_teach)
local ctx -- craft context shared by the job runner and teaching
local rediscover

-- A notice with an immediate status refresh (api.notify only sets it), under the heading "Crafting"
-- unless another is given.
local function say(text, color, heading)
  api.notify(text, color, heading or "Crafting")
  api.updateStatus()
end

local shortName = storage.prettyName -- "Oak Planks", the name players read

-- Stock reserved for queued or running crafts. Reservations use plain keys (id@), so a bare id
-- (all variants) is held back by its plain reservation too.
local function reservedFor(key)
  if not runner then
    return 0
  end
  local id, nbt = storage.parseKey(key)
  local total = jobs.reserved(runner, key)
  if nbt == nil then
    total = total + jobs.reserved(runner, storage.plainKey(id))
  end
  return total
end

local function anyCrafterOnline()
  for _, entry in ipairs(crafters) do
    if entry.online then
      return true
    end
  end
  return false
end

-- Tells the terminal whether the crafting recipe type is available, only when that state changes.
local function updateCraftTypes()
  local terminal = api.terminal
  if not terminal or type(terminal.setCraftTypes) ~= "function" then
    return
  end
  local online = anyCrafterOnline()
  if online == craftTypesOnline then
    return
  end
  local ok, err = pcall(terminal.setCraftTypes, online and { "minecraft:crafting" } or {})
  if ok then
    craftTypesOnline = online
  else
    print("setCraftTypes failed: " .. tostring(err))
  end
end

-- The recipe a click on `key` would craft, nil when there is none or no crafter is known.
local function craftRecipe(key)
  if #crafters == 0 or not book then
    return nil
  end
  return recipes.get(book, key)
end

-- One 3x3 grid row of a recipe for its tooltip, e.g. "Row 1: oak_planks, -, -".
local function gridRow(record, row)
  local cells = {}
  for column = 1, 3 do
    local key = record.grid[(row - 1) * 3 + column]
    cells[column] = key and storage.prettyName(key) or "-"
  end
  return string.format("Row %d: %s", row, table.concat(cells, ", "))
end

-- The teaching view: Learn and Done, then one tile per taught recipe (Shift+click forgets it). A
-- recipe whose tile key would pass storage.MAX_KEY is left out.
local function sendTeach(player)
  local entries = {
    { name = "minecraft:crafting_table", key = LEARN_KEY, count = 0, label = "Learn", group = "teach", column = 1 },
    { name = "minecraft:barrier", key = DONE_KEY, count = 0, label = "Done", group = "teach", column = 9 },
  }
  local outputs = {}
  for _, record in pairs(book.recipes) do
    if #(RECIPE_PREFIX .. record.output.key) <= storage.MAX_KEY then
      outputs[#outputs + 1] = record
    end
  end
  table.sort(outputs, function(a, b) return a.output.key < b.output.key end)
  for _, record in ipairs(outputs) do
    if #entries >= storage.MAX_RESULTS then
      break
    end
    entries[#entries + 1] = {
      name = record.output.name, key = RECIPE_PREFIX .. record.output.key, count = 0, group = "recipes",
      tooltip = { gridRow(record, 1), gridRow(record, 2), gridRow(record, 3), "Shift+click to forget" }
    }
  end
  local groups = {
    { id = "teach", title = "Lay out the recipe in Deposit" },
    { id = "recipes", title = "Taught recipes" },
  }
  local ok, err = pcall(api.terminal.setResults, player, entries, groups)
  if not ok then
    print("setResults failed: " .. tostring(err))
  end
end

-- Adds craft hints to the main view: "Shift+left: amount, crafts what is missing" and "Middle click: craft more" on tiles that have a recipe, a reserved
-- line on tiles held back for queued crafts, and a craftable tile (count 0) for every recipe whose
-- output matches the query and is not stocked or listed. Stocked items stay first and the list
-- never exceeds the 1024 entry limit. Returns the number of craftable tiles that matched.
local function addCraftEntries(entries, query)
  local index = api.getIndex()
  local listed = {}
  for _, entry in ipairs(entries) do
    local key = entry.key or entry.name
    listed[key] = true
    local lines = {}
    local variants = index.variants and index.variants[key]
    if craftRecipe(key) and not (variants and #variants >= 2) then -- a folder opens on left click
      lines[#lines + 1] = "Shift+left: amount, crafts what is missing"
      lines[#lines + 1] = "Middle click: craft more"
    end
    local held = reservedFor(key)
    if held > 0 then
      lines[#lines + 1] = string.format("%d reserved for crafting", held)
    end
    if #lines > 0 then
      local tooltip = {}
      for _, line in ipairs(entry.tooltip or {}) do
        tooltip[#tooltip + 1] = line
      end
      for _, line in ipairs(lines) do
        tooltip[#tooltip + 1] = line
      end
      entry.tooltip = tooltip
    end
  end

  if #crafters == 0 or not book then
    return 0
  end
  local offers = {}
  for _, record in pairs(book.recipes) do
    local output = record.output
    if not listed[output.key] and storage.count(index, output.key) == 0 and storage.matchesQuery(output.name, query) then
      offers[#offers + 1] = output
    end
  end
  table.sort(offers, function(a, b)
    if a.name ~= b.name then
      return a.name < b.name
    end
    return a.key < b.key
  end)
  for _, output in ipairs(offers) do
    if #entries < storage.MAX_RESULTS then
      entries[#entries + 1] = {
        name = output.name, key = output.key, count = 0, craftable = true,
        tooltip = { "Craftable: click, then amount" }
      }
    end
  end
  return #offers
end

-- Finds the crafting turtles again (they may have been attached, detached or restarted) and
-- empties newly found ones. Waits while a craft is running: a busy turtle must not be disturbed.
function rediscover()
  if not net then
    return
  end
  for _, entry in ipairs(crafters) do
    if entry.busy then
      rediscoverPending = true
      return
    end
  end
  rediscoverPending = false

  -- discover yields, so a job may start meanwhile: merge into the existing records instead of
  -- replacing them (a replaced record would lose its busy flag and let a second job use the turtle).
  local found = crafter.discover(peripheral, net, nextId, api.settings.crafters)
  for _, entry in ipairs(crafter.merge(crafters, found)) do
    local ok, err = crafter.emptyTurtle(api.getIndex(), entry, net, nextId)
    if not ok then
      print("Crafter " .. entry.name .. ": " .. tostring(err))
    end
  end
  updateCraftTypes()
end

local function now()
  return os.epoch("utc") / 1000
end

-- True when a crafter is online; looks for one again first when none is. `throttled` (the stock keeper)
-- skips that search when one found nothing within REDISCOVER_WINDOW_SECONDS.
local function ensureCrafter(throttled)
  if anyCrafterOnline() then
    return true
  end
  if throttled and searchFailedAt and now() - searchFailedAt < REDISCOVER_WINDOW_SECONDS then
    return false
  end
  rediscover()
  if anyCrafterOnline() then
    searchFailedAt = nil
    return true
  end
  searchFailedAt = now()
  return false
end

-- Teaching clicks. Every "@" key reaches here and is handled, or deliberately ignored. Only the
-- current teacher may use Learn, Done and recipe tiles.
function M.menuClick(player, key, button, shift)
  local isRecipe = string.sub(key, 1, #RECIPE_PREFIX) == RECIPE_PREFIX
  if key ~= TEACH_KEY and key ~= LEARN_KEY and key ~= DONE_KEY and not isRecipe then
    return false
  end

  if key == TEACH_KEY then
    if api.isRemote(player) or button ~= STACK_BUTTON then
      return true
    end
    if not ensureCrafter() then
      say(NO_CRAFTER, colors.orange, "Teaching")
      return true
    end
    local ok, err = teaching.enter(teach, player)
    if not ok then
      say(err, colors.orange, "Teaching")
      return true
    end
    api.setView(player, TEACH_VIEW)
    api.refreshPlayer(player)
    return true
  end

  if teach.teacher ~= player then
    return true
  end

  if key == LEARN_KEY then
    local turtle
    for _, entry in ipairs(crafters) do
      if entry.online and not entry.busy then
        turtle = entry
        break
      end
    end
    if not turtle then
      say(anyCrafterOnline() and "All crafters busy" or NO_CRAFTER, colors.orange, "Teaching")
      return true
    end
    turtle.busy = true -- the job runner must not use it meanwhile
    local ran, ok, message = pcall(teaching.learn, teach, ctx, turtle, player)
    turtle.busy = false
    os.queueEvent(jobs.WAKE_EVENT) -- a job may have waited for this crafter
    if not ran then
      print("Learn failed: " .. tostring(ok))
      ok, message = false, "Learn failed, see the computer"
    end
    api.notify(tostring(message), ok and nil or colors.orange, "Teaching")
    api.refreshPlayer(player)
  elseif key == DONE_KEY then
    api.setView(player, nil)
    teaching.done(teach, ctx)
    api.updateStatus()
  elseif button == STACK_BUTTON and shift == true then
    local ok, message = teaching.forget(ctx, string.sub(key, #RECIPE_PREFIX + 1))
    api.notify(tostring(message), ok and nil or colors.orange, "Teaching")
    api.refreshPlayer(player)
  end
  return true
end

-- Queues a craft of `amount` of `key`; `deliver` (true or { station = id }) sends the result to the output
-- slots or that vault station (see craft_jobs).
-- Returns true when it was queued, else false, a short reason (nil when there is no recipe for the
-- key) and, when the ingredients fall short, how many could be crafted instead; the caller decides how
-- to tell the player. A queued craft returns true, nil, nil, the amount queued.
-- options (optional, the stock keeper's restock): limit(free) -> free' narrows the usable stock;
-- partial = true crafts what the stock covers when it falls short of `amount` (a whole number of crafts);
-- submit = job options (quiet, onDone); throttled = see ensureCrafter; noRefresh = true leaves the
-- viewers' refresh to the caller.
local function queueCraft(player, key, amount, deliver, options)
  options = options or {}
  if not recipes.get(book, key) then
    return false
  end
  if not ensureCrafter(options.throttled) then
    return false, NO_CRAFTER
  end
  local free = jobs.freeStock(runner, api.getIndex())
  if options.limit then
    free = options.limit(free)
  end
  local plan, failure = planner.plan(book, free, key, amount)
  if not plan then
    local possible = planner.maxCraftable(book, free, key, amount)
    if not options.partial then
      return false, planner.describe(failure), possible
    end
    if possible < 1 then
      return false, planner.describe(failure)
    end
    amount = possible
    plan, failure = planner.plan(book, free, key, amount)
    if not plan then
      return false, planner.describe(failure)
    end
  end
  local ok, err = jobs.submit(runner, player, key, amount, plan, deliver, nil, options.submit)
  if not options.noRefresh then
    api.refreshAll() -- also shows the new reservations
  end
  if ok then
    return true, nil, nil, amount
  end
  return false, tostring(err)
end

-- The answer of a prompt under an "@craft:" key: craft the full amount, whatever is in stock.
local function onRequest(player, key, amount)
  if type(player) ~= "string" or type(key) ~= "string" or type(amount) ~= "number" or #key > storage.MAX_KEY then
    return
  end
  local ok, reason = queueCraft(player, key, amount)
  if ok then
    api.notify(string.format("Queued: craft %d %s", amount, shortName(key)), nil, "Crafting")
  elseif reason then
    say(reason, colors.orange)
  end
end

-- Hook of vault: the amount prompt asked for more than storage held. Crafts the missing part.
-- Returns true only when that craft was queued; otherwise false and the short reason, which vault
-- shows with its own "Only N available" (nothing is shown here, a second notice would replace it).
-- `opts` ({ station = id } for a station delivery, else nil) sends the finished craft to that station.
function M.shortfall(player, key, missing, opts)
  if type(player) ~= "string" or type(key) ~= "string" or type(missing) ~= "number" or #key > storage.MAX_KEY
      or missing ~= math.floor(missing) or missing < 1 or missing > planner.MAX_AMOUNT then
    return false
  end
  local ok, reason, possible = queueCraft(player, key, missing, opts and opts.station and { station = opts.station } or true)
  if ok then
    api.notify(string.format("Queued: craft %d %s", missing, shortName(key)), nil, "Crafting")
    return true
  end
  return false, reason, possible
end

-- Hook of vault's stock keeper (api.restock): quietly crafts up to `missing` more of `key` into storage,
-- from stock beyond what `spare(plainKey)` allows to be used, minus what queued or running crafts (the
-- keeper's or a player's) still have to make. Makes less than `missing` when the spare stock only covers
-- part (a whole number of crafts). Does not refresh the viewers: the keeper does that once per tick.
-- Returns the amount queued, or 0 and a short reason (none when there is no recipe or nothing to do).
-- A restock job that failed later is reported once, by the next restock of the same key (within
-- api.restockBackoffSeconds, vault's back-off for a failed item, and only while something is still missing).
function M.restock(key, missing, spare)
  if type(key) ~= "string" or type(missing) ~= "number" or #key > storage.MAX_KEY
      or missing ~= math.floor(missing) or missing < 1 or missing > planner.MAX_AMOUNT or type(spare) ~= "function" then
    return 0
  end
  local want = missing - jobs.pending(runner, key)
  local remembered = restockFailures[key]
  restockFailures[key] = nil
  if want <= 0 then
    return 0
  end
  if remembered and now() - remembered.at < api.restockBackoffSeconds then
    return 0, remembered.message
  end
  local ok, reason, _, made = queueCraft(nil, key, want, false, {
    throttled = true, partial = true, noRefresh = true,
    limit = function(stock)
      return function(plainKey)
        return math.min(stock(plainKey), math.max(0, tonumber(spare(plainKey)) or 0))
      end
    end,
    submit = {
      quiet = true,
      onDone = function(success, message)
        restockFailures[key] = (not success) and { message = tostring(message), at = now() } or nil
      end,
    },
  })
  if ok then
    return made
  end
  return 0, reason
end

-- Opens the Order box for a recipe: default one craft's output, or `outputCount` when given, or the most
-- possible when `max` is true. The result stays in storage.
local function openOrder(player, record, outputCount, max)
  local default = record.output.count
  if type(outputCount) == "number" and outputCount >= 1 then
    default = math.floor(outputCount)
  end
  if max == true then
    default = math.max(default, planner.maxCraftable(book, jobs.freeStock(runner, api.getIndex()), record.output.key, planner.MAX_AMOUNT))
  end
  default = math.min(default, planner.MAX_AMOUNT)
  -- vault's api.promptAmount adds the configured promptSteps.
  local options = { confirm = PROMPT_CONFIRM, item = (storage.parseKey(record.output.key)) }
  local opened, shown = pcall(api.promptAmount, player, CRAFT_PREFIX .. record.output.key, default, options)
  if not opened or shown == false then
    say("Cannot ask an amount for this item", colors.orange)
  end
end

-- The recipe viewer's "+" on a recipe nobody taught: crafts it once from the event's layout (one craft's
-- output count, or the most possible when `max`), crafting missing ingredients through the taught
-- recipes. The result stays in storage, and a successful craft teaches the recipe (the same record
-- and file as Learn). Returns false when it cannot even be tried and the notice is not shown yet.
local function craftFromLayout(player, recipeId, outputName, outputCount, max, layout)
  local request = {
    layout = layout, outputName = outputName, outputCount = outputCount, player = player, recipeId = recipeId, crafts = 1,
  }
  local free = jobs.freeStock(runner, api.getIndex())
  local record, reason = layouts.build(book, free, request)
  if not record then
    if reason == "truncated" then
      say("Too many alternatives in this recipe, teach it instead", colors.orange)
      return true
    end
    return false
  end
  if not ensureCrafter() then
    say(NO_CRAFTER, colors.orange)
    return true
  end
  local view = layouts.overlay(book, record)
  local key = record.output.key
  local amount = record.output.count
  if max == true then
    amount = math.max(amount, planner.maxCraftable(view, free, key, planner.MAX_AMOUNT))
  end
  local plan, failure = planner.plan(view, free, key, amount)
  if not plan then
    say(planner.describe(failure), colors.orange)
    return true
  end
  layouts.markProvisional(plan, record)
  local learn = function()
    if recipes.get(book, key) then return nil end -- taught meanwhile: keep that one
    local saved, err = recipes.store(book, record)
    if saved then return "recipe learned" end
    return "recipe not saved: " .. tostring(err)
  end
  local ok, err = jobs.submit(runner, player, key, amount, plan, false, learn)
  api.refreshAll() -- also shows the new reservations
  if ok then
    api.notify(string.format("Queued: craft %d %s", amount, shortName(key)), nil, "Crafting")
  else
    say(tostring(err), colors.orange)
  end
  return true
end

-- The recipe viewer's "+" button: ask how many, defaulting to one craft (or the most possible). A
-- recipe nobody taught is crafted from the event's layout (craftFromLayout).
local function onCraft(player, recipeId, outputName, outputCount, max, layout)
  if type(player) ~= "string" or type(outputName) ~= "string" then
    return
  end
  local record, why = recipes.findByOutputName(book, outputName)
  if not record then
    if why == "ambiguous" then
      say("Several taught recipes make " .. shortName(outputName), colors.orange)
    elseif layout == nil or not craftFromLayout(player, recipeId, outputName, outputCount, max, layout) then
      say("Teach this recipe first", colors.orange)
    end
    return
  end
  openOrder(player, record, outputCount, max)
end

-- Middle click on an item tile: the Order box for its recipe (vault never pins on middle click).
-- Without a recipe it says so. Other clicks stay vault's.
function M.itemClick(player, key, button, shift)
  if button ~= MIDDLE_BUTTON or shift == true then
    return false
  end
  local record = book and recipes.get(book, key)
  if not record then
    say("Teach this recipe first", colors.orange)
    return true
  end
  openOrder(player, record)
  return true
end

-- Opens rednet on the first wired modem. Returns true when one is open.
local function openModem()
  for _, name in ipairs(peripheral.getNames()) do
    if peripheral.getType(name) == "modem" then
      local okWireless, wireless = pcall(peripheral.call, name, "isWireless")
      if okWireless and wireless == false and pcall(rednet.open, name) then
        return true
      end
    end
  end
  return false
end

function M.init(plusApi)
  api = plusApi
  local settings = api.settings
  settings.teachTimeoutSeconds = tonumber(settings.teachTimeoutSeconds) or M.defaults.teachTimeoutSeconds
  if settings.teachTimeoutSeconds < MIN_TEACH_SECONDS then
    settings.teachTimeoutSeconds = MIN_TEACH_SECONDS
  end
  settings.craftingPaused = settings.craftingPaused == true
  api.setPresenceNote(settings.craftingPaused and "crafting paused" or nil)
  teach = teaching.new(settings.teachTimeoutSeconds)
  crafters, net, craftTypesOnline, rediscoverPending, rediscoverQueued = {}, nil, nil, false, false
  restockFailures, searchFailedAt = {}, nil

  local warnings
  book, warnings = recipes.load(recipes.PATH)
  for _, warning in ipairs(warnings) do
    print("Recipes: " .. warning)
  end
  nextId = crafter.nextId(os.getComputerID())
  if openModem() then
    net = rednet
  else
    for _, name in ipairs(peripheral.getNames()) do
      if peripheral.getType(name) == "turtle" then
        print("No wired modem found: crafting turtles are off.")
        break
      end
    end
  end
  ctx = {
    getIndex = api.getIndex, rescan = api.rescan,
    terminalName = api.terminalName, stations = api.stations, net = net, nextId = nextId, book = book, crafters = crafters,
    notify = say, progress = api.progress,
    paused = function() return api.settings.craftingPaused == true end,
    -- Also runs inside job coroutines, which must never talk to the turtles for discovery: ask
    -- the worker to do it.
    afterChange = function()
      api.afterChange()
      updateCraftTypes()
      if rediscoverPending and not rediscoverQueued and runner and jobs.idle(runner) then
        rediscoverQueued = true
        os.queueEvent(REDISCOVER_EVENT)
      end
    end,
  }
  runner = jobs.new(ctx)
  rediscover()
  print("Crafters: " .. #crafters)
end

-- Craft hints and craftable tiles in the main view.
function M.entries(player, query, entries)
  return addCraftEntries(entries, query)
end

-- The Teach tile when a crafter is online (not for remote viewers); vault places it top right.
function M.tiles(player)
  if anyCrafterOnline() and not api.isRemote(player) then
    return { { name = "minecraft:crafting_table", key = TEACH_KEY, label = "Teach recipe" } }
  end
  return {}
end

function M.render(player, viewKey)
  if viewKey == TEACH_VIEW and teach.teacher == player then
    sendTeach(player)
    return true
  end
  return false
end

function M.reserved(key)
  return reservedFor(key)
end

function M.event(event, a, b, c, d, e, f, g)
  if event == PAUSE_EVENT then
    api.updateStatus()
    return true
  elseif event == REDISCOVER_EVENT then
    rediscoverQueued = false
    rediscover()
    api.refreshAll()
    return true
  elseif event == "peripheral" or event == "peripheral_detach" then
    rediscover()
    api.refreshAll()
    return true
  elseif a ~= api.terminalName then
    return false
  elseif event == "terminal_open" then
    teaching.onOpen(teach, b)
  elseif event == "terminal_close" then
    teaching.onClose(teach, b, os.epoch("utc") / 1000)
  elseif event == "terminal_request" then
    -- Only "@craft:" keys are ours; an item key is vault's take prompt.
    if type(c) == "string" and string.sub(c, 1, #CRAFT_PREFIX) == CRAFT_PREFIX then
      onRequest(b, string.sub(c, #CRAFT_PREFIX + 1), d)
      return true
    end
    return false
  elseif event == "terminal_craft" then
    onCraft(b, c, d, e, f, g)
    return true
  elseif event == "terminal_deposit" and teach.teacher then
    -- Deposits stay in the slots while someone teaches: they are the recipe grid.
    local notice = teaching.onDeposit(teach, b)
    if notice then
      say(notice, colors.orange, "Teaching")
    else
      api.updateStatus()
    end
    return true
  end
  return false
end

function M.status()
  local lines = {}
  if api.settings.craftingPaused then
    lines[#lines + 1] = { text = "Crafting paused", color = colors.yellow }
  end
  if teach.teacher then
    lines[#lines + 1] = { text = teach.teacher .. " is teaching: deposits paused", color = colors.yellow }
  end
  return lines
end

function M.tick(now)
  if teach.teacher and teaching.expired(teach, now) then
    api.setView(teach.teacher, nil)
    teaching.done(teach, ctx)
    api.notify("Teaching ended (teacher away)", colors.orange, "Teaching")
  end
end

-- Runs the craft jobs beside vault's own coroutines.
function M.task()
  jobs.loop(runner)
end

function M.busy()
  return runner ~= nil and jobs.working(runner)
end

-- net_lib commands (vault's `commands` hook). A handler only sets the setting, saves it and queues events;
-- the job loop and the worker act on them. Both are always offered, and repeating one is harmless.
local function setPaused(paused)
  if api.settings.craftingPaused == paused then
    return true, paused and "Already paused" or "Already running"
  end
  api.settings.craftingPaused = paused
  local ok, why = api.saveSettings()
  if not ok then
    api.settings.craftingPaused = not paused
    return false, "Could not save: " .. tostring(why)
  end
  os.queueEvent(jobs.WAKE_EVENT) -- the job loop looks at the queue again (resume starts the waiting crafts)
  os.queueEvent(PAUSE_EVENT)
  api.setPresenceNote(paused and "crafting paused" or nil)
  return true, paused and "Crafting paused" or "Crafting resumed"
end

function M.commands()
  return {
    pause_crafting = { label = "Pause crafting", order = 1, run = function() return setPaused(true) end },
    resume_crafting = { label = "Resume crafting", order = 2, run = function() return setPaused(false) end },
  }
end

return M
