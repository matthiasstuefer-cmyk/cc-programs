-- Vault's rednet helper. It uses vault's rednet modems and only runs while vault is running.
local storage = require("cc_storage_terminal.storage_index")
local targets = require("vault.stock_targets")
local saveFile = require("vault.save_file")
local text = require("ui_lib.text")
local clean = require("net_lib.message").clean
local proto = require("steward.vault_proto")
local inventories = require("steward.vault_inventories")
local ccRequire = require("cc.require")

local M = { name = "steward", defaults = { steward = nil } }
local CONFIG = "/.storage_demo.dat"
local VIEW, BACK = "@steward", "@steward:back"
local ALLOW, DENY = "@steward:allow:", "@steward:deny:"
local YIELD_EVENT = "steward_vault_continue"
local CONTROL_REPLIES_PER_SECOND = 8
-- The paired steward's requests: a token bucket, a burst of 8 then 4 per second sustained.
local REQUEST_BURST, REQUEST_REFILL_PER_SECOND = 8, 4
-- How far can_make searches (a recipe's maxCraftable); a result at this limit is reported as capped.
local CAN_MAKE_LIMIT = 100000

local api, pending, sequence, requestBudget, controlBudget, recipes

local function validSender(id)
  return type(id) == "number" and id >= 0 and id <= 2147483647 and id == math.floor(id)
end

function M.init(vaultApi)
  api, pending, sequence = vaultApi, nil, 0
  requestBudget, controlBudget = { tokens = REQUEST_BURST, at = nil }, { resetAt = 0 }
end

local function takeBudget(budget, limit)
  local now = os.clock()
  if now >= budget.resetAt then
    budget.used, budget.resetAt = 0, now + 1
  end
  if budget.used >= limit then return false end
  budget.used = budget.used + 1
  return true
end

local function takeToken(bucket)
  local now = os.clock()
  if bucket.at then
    bucket.tokens = math.min(REQUEST_BURST, bucket.tokens + math.max(0, now - bucket.at) * REQUEST_REFILL_PER_SECOND)
  end
  bucket.at = now
  if bucket.tokens < 1 then return false end
  bucket.tokens = bucket.tokens - 1
  return true
end

-- extra: optional wire fields (queued, stations, known) merged into the reply.
local function send(sender, id, ok, items, made, reason, extra)
  local packet = {
    v = proto.V, kind = "reply", id = id, ok = ok, items = items, made = made,
    reason = reason and clean(reason, proto.MAX_REASON),
  }
  for field, value in pairs(extra or {}) do packet[field] = value end
  rednet.send(sender, packet, proto.PROTOCOL)
end

-- One allowance covers every sender, so changing computer IDs cannot amplify refusal traffic.
local function sendControl(sender, id, ok, reason)
  if takeBudget(controlBudget, CONTROL_REPLIES_PER_SECOND) then
    send(sender, id, ok, nil, nil, reason)
  end
end

local function pair(sender, id)
  if sender == api.settings.steward then
    sendControl(sender, id, true)
  elseif pending then
    if pending.sender == sender then
      pending.id = id
    else
      sendControl(sender, id, false, "pair pending")
    end
  else
    sequence = sequence + 1
    pending = { sender = sender, id = id, serial = tostring(sequence) }
    api.notify("Computer #" .. sender .. " wants to pair. Open the Steward tile.", nil, "Steward")
    api.refreshAll()
  end
end

local function canonicalKey(key)
  local name, variant = storage.parseKey(key)
  if variant ~= nil then return key, key end
  local plain = storage.plainKey(name)
  if #plain > proto.MAX_KEY then return key, plain end
  return plain, plain
end

local function yieldEveryBatch()
  local visited = 0
  return function()
    visited = visited + 1
    if visited == 128 then
      visited = 0
      os.queueEvent(YIELD_EVENT)
      os.pullEvent(YIELD_EVENT)
    end
  end
end

local function yieldingIterator(iterate)
  return function(values)
    local step = yieldEveryBatch()
    local advance, state, first = iterate(values)
    return function(_, prior)
      local key, value = advance(state, prior)
      if key ~= nil then step() end
      return key, value
    end, nil, first
  end
end

local function readRecipes()
  if not recipes then
    -- Reuse the crafter's loader and recovery rules. The private require gives its key collection
    -- and record validation cooperative iterators without changing any other vault task's globals.
    local env = setmetatable({ pairs = yieldingIterator(pairs), ipairs = yieldingIterator(ipairs) }, { __index = _G })
    local requireRecipe, pkg = ccRequire.make(env, "/")
    env.require, env.package = requireRecipe, pkg
    pkg.path, pkg.searchpath = package.path, package.searchpath
    pkg.loaded["cc_storage_terminal.storage_index"] = storage
    pkg.loaded["vault.save_file"] = saveFile
    local ok, module = pcall(requireRecipe, "storage_crafter.recipes")
    if not ok then return end
    recipes = module
  end
  return recipes, recipes.load()
end

local function searchQueries(query)
  local filter, term = query:match("^(@%S*%s*)(.*)$")
  filter, term = filter or "", term or query
  term = term:gsub("%s+", "_")
  local singular
  if #term > 1 and term:sub(-1) == "s" then singular = filter .. term:sub(1, -2) end
  return filter .. term, singular
end

-- Keep only the best 20 rows while scanning. Work in batches so a large index doesn't stall vault.
local function scanItems(kind, query, index, recipes, book)
  local rows, yieldScan = {}, yieldEveryBatch()
  local search, singular = searchQueries(query)

  local function offer(key, count, want)
    if not proto.isKey(key) then return end
    local id = storage.parseKey(key)
    if search ~= "" and not storage.matchesQuery(id, search)
      and not (singular and storage.matchesQuery(id, singular)) then return end
    local name = clean(text.prettyName(id), proto.MAX_NAME)
    if name == "" then return end
    local position = #rows + 1
    for i, row in ipairs(rows) do
      local higher = kind == "low" and count < row.count or kind == "items" and count > row.count
      if higher or (count == row.count and key < row.key) then
        position = i
        break
      end
    end
    if position <= proto.MAX_ITEMS then
      local craftable = recipes ~= nil and recipes.get(book, key) ~= nil
      table.insert(rows, position, { key = key, name = name, count = count, craftable = craftable, want = want })
      rows[proto.MAX_ITEMS + 1] = nil
    end
  end

  if kind == "low" then
    local demand = api.demand()
    local stock = targets.load().targets
    for key, amount in pairs(stock) do
      demand[key] = (demand[key] or 0) + amount
      yieldScan()
    end
    for key, want in pairs(demand) do
      local have = storage.count(index, key)
      if have < want then offer(key, have, want) end
      yieldScan()
    end
  else
    for key, count in pairs(index.keyTotals) do
      if count > 0 then offer(key, count) end
      yieldScan()
    end
    for key, record in pairs(book and book.recipes or {}) do
      local wireKey, stockKey = canonicalKey(key)
      if recipes.get(book, wireKey) == record then
        local count = storage.count(index, stockKey)
        -- A long bare recipe key can represent a stack whose plain key did not fit on the wire.
        if count == 0 or wireKey ~= stockKey then offer(wireKey, count) end
      end
      yieldScan()
    end
  end
  return rows
end

local function stationNames(list)
  local names = {}
  for _, row in ipairs(list) do
    if #names >= proto.MAX_STATIONS then break end
    if proto.isStationName(row.name) then names[#names + 1] = row.name end
  end
  return names
end

-- deliver, keep and stations: the station is resolved by id or name; an unknown one is refused with the
-- names that exist so the steward can ask again.
local function handleStations(sender, request)
  -- The steward package can be updated before the vault package: refuse instead of raising.
  if type(api.stations) ~= "function" or (request.kind == "deliver" and type(api.deliver) ~= "function") then
    send(sender, request.id, false, nil, nil, "Update vault to use this")
    return
  end
  local handle = api.stations()
  if request.kind == "stations" then
    local rows = {}
    -- A saved station the wire cannot carry is skipped so the others stay discoverable.
    for _, row in ipairs(handle.list()) do
      if #rows >= proto.MAX_STATIONS then break end
      if proto.isStationId(row.id) and proto.isStationName(row.name) then
        rows[#rows + 1] = { id = row.id, name = row.name, imports = row.imports == true }
      end
    end
    send(sender, request.id, true, nil, nil, nil, { stations = rows })
    return
  end
  local station
  if request.station ~= nil then
    station = handle.find(request.station)
    if not station then
      send(sender, request.id, false, nil, nil, proto.UNKNOWN_STATION .. tostring(request.station),
        { known = stationNames(handle.list()) })
      return
    end
  end
  if request.kind == "keep" then
    local ok, why = handle.setKeepRule(station.id, request.key, request.count)
    send(sender, request.id, ok == true, nil, nil, why)
    return
  end
  local result = api.deliver(request.key, request.count, station and station.id)
  local text = result.text ~= "" and result.text or nil
  send(sender, request.id, result.moved > 0 or result.queued == true, nil, result.moved, text,
    { queued = result.queued == true })
end

local function stillPaired(sender)
  return sender == api.settings.steward
end

local function ingredientRows(counts, crafts)
  local keys = {}
  for key in pairs(counts) do keys[#keys + 1] = key end
  table.sort(keys)
  local rows = {}
  for _, key in ipairs(keys) do
    if #rows >= proto.MAX_INGREDIENTS then break end
    rows[#rows + 1] = { key = key, name = clean(text.prettyName((storage.parseKey(key))), proto.MAX_NAME),
      count = counts[key] * crafts }
  end
  return rows
end

-- recipe: what one request of a craftable item needs, how many can be made now from spare stock (stock minus
-- queued crafts' reservations), and what is missing for the requested count.
local function handleRecipe(sender, request)
  if type(api.reserved) ~= "function" then
    send(sender, request.id, false, nil, nil, "Update vault to use this")
    return
  end
  local recipes, book = readRecipes()
  if not stillPaired(sender) then return end
  local planner = recipes and select(2, pcall(require, "storage_crafter.craft_planner"))
  -- No crafter, no recipes file or an unreadable one all leave an empty book.
  if type(planner) ~= "table" or next(book.recipes) == nil then
    send(sender, request.id, false, nil, nil, "No crafter recipes")
    return
  end
  local key = canonicalKey(request.key)
  local record = recipes.get(book, key)
  if not record then
    local name = clean(text.prettyName((storage.parseKey(key))), proto.MAX_NAME)
    send(sender, request.id, false, nil, nil, "No recipe for " .. name)
    return
  end
  local index = api.getIndex()
  local function freeStock(stockKey)
    return storage.count(index, stockKey) - api.reserved(stockKey)
  end
  local output = record.output.count
  local count = request.count or output
  local plan, failure = planner.plan(book, freeStock, key, count)
  local missing = {}
  if not plan then
    if failure.reason ~= "missing" then
      send(sender, request.id, false, nil, nil, planner.describe(failure))
      return
    end
    local counts = {}
    for _, entry in ipairs(failure.missing) do counts[entry.key] = entry.count end
    missing = ingredientRows(counts, 1)
  end
  local crafts = math.ceil(count / output)
  if not stillPaired(sender) then return end
  local canMake = planner.maxCraftable(book, freeStock, key, CAN_MAKE_LIMIT)
  send(sender, request.id, true, nil, nil, nil, { recipe = {
    output_count = output, ingredients = ingredientRows(recipes.ingredients(record), crafts),
    can_make = canMake, missing = missing,
    capped = canMake + output > CAN_MAKE_LIMIT or nil, -- the search stopped at its limit: there may be more
  } })
end

local function handleInventories(sender, request)
  if type(api.getIndex) ~= "function" then
    send(sender, request.id, false, nil, nil, "Update vault to use this")
    return
  end
  local ok, result = pcall(inventories.read, api, request.filter, {
    yield = function()
      os.queueEvent(YIELD_EVENT)
      os.pullEvent(YIELD_EVENT)
    end,
  })
  if not stillPaired(sender) then return end
  if not ok then
    send(sender, request.id, false, nil, nil, "Could not read inventories")
    return
  end
  send(sender, request.id, true, nil, nil, nil, { inventories = result })
end

local function handle(sender, msg)
  local request, reason, id = proto.validateRequest(msg)
  if not request then
    if id then sendControl(sender, id, false, reason) end
    return
  end
  if request.kind == "pair" then
    pair(sender, request.id)
    return
  end
  if sender ~= api.settings.steward then
    sendControl(sender, request.id, false, "not paired")
    return
  end
  if not takeToken(requestBudget) then
    sendControl(sender, request.id, false, "busy")
    return
  end
  if request.kind == "deliver" or request.kind == "keep" or request.kind == "stations" then
    handleStations(sender, request)
    return
  end
  if request.kind == "recipe" then
    handleRecipe(sender, request)
    return
  end
  if request.kind == "inventories" then
    handleInventories(sender, request)
    return
  end
  local recipes, book = readRecipes()
  if sender ~= api.settings.steward then return end
  local index = api.getIndex()
  if request.kind == "craft" then
    local key, stockKey = canonicalKey(request.key)
    if storage.count(index, stockKey) == 0 and (not recipes or not recipes.get(book, key)) then
      send(sender, request.id, false, nil, nil, "Unknown item")
      return
    end
    local made, why = api.restock(key, request.count)
    send(sender, request.id, made > 0, nil, made, why)
  else
    local query = (request.query or ""):lower():match("^%s*(.-)%s*$")
    local rows = scanItems(request.kind, query, index, recipes, book)
    if sender == api.settings.steward then send(sender, request.id, true, rows) end
  end
end

function M.task()
  if not rednet then return end
  while true do
    local sender, msg = rednet.receive(proto.PROTOCOL)
    if sender == nil then return end
    if validSender(sender) then handle(sender, msg) end
  end
end

function M.tiles(player)
  if pending then
    return { { name = "minecraft:book", key = VIEW, label = "Steward" } }
  end
end

function M.render(player, viewKey)
  if viewKey ~= VIEW then return false end
  local entries = { { name = "minecraft:arrow", key = BACK, label = "Back", count = 0 } }
  local heading = "Steward pairing"
  if pending then
    heading = "Pair with computer #" .. pending.sender .. "?"
    entries[#entries + 1] = { name = "minecraft:book", key = ALLOW .. pending.serial, label = "Allow", count = 0 }
    entries[#entries + 1] = { name = "minecraft:barrier", key = DENY .. pending.serial, label = "Deny", count = 0 }
  end
  for _, entry in ipairs(entries) do entry.group = "pairing" end
  local ok, err = pcall(api.terminal.setResults, player, entries, { { id = "pairing", title = heading } })
  if not ok then print("Steward setResults failed: " .. tostring(err)) end
  return true
end

-- The settings file has one writer, vault's api.saveSettings; the version and the pair live in api.settings so
-- the next save keeps them. An older vault without it gets the old read-modify-write below.
local function savePair(sender)
  if type(api.saveSettings) == "function" then
    local oldSteward, oldVersion = api.settings.steward, api.settings.version
    api.settings.steward, api.settings.version = sender, api.settings.version or 1
    local ok = api.saveSettings()
    if not ok then
      api.settings.steward, api.settings.version = oldSteward, oldVersion
    end
    return ok == true
  end
  local config, info = saveFile.read(CONFIG, function(content)
    local ok, data = pcall(textutils.unserialize, content)
    if ok and type(data) == "table" then return data end
  end)
  if not config then return false end
  config.version = config.version or 1
  config.steward = sender
  return saveFile.save(CONFIG, textutils.serialize(config), { replaceBad = info.mainBad })
end

function M.menuClick(player, key, button)
  if key ~= VIEW and key ~= BACK and key:sub(1, #ALLOW) ~= ALLOW and key:sub(1, #DENY) ~= DENY then
    return false
  end
  if button ~= 1 then return true end
  if key == BACK or (key == VIEW and pending) then
    api.setView(player, key == VIEW and VIEW or nil)
    api.refreshPlayer(player)
  elseif pending and (key == ALLOW .. pending.serial or key == DENY .. pending.serial) then
    local allow = key == ALLOW .. pending.serial
    if allow then
      local ok, saved = pcall(savePair, pending.sender)
      if not ok or not saved then
        api.notify("Could not save pairing. Try Allow again.", nil, "Steward")
        api.updateStatus()
        return true
      end
      api.settings.steward = pending.sender
    end
    local decided = pending
    pending = nil
    send(decided.sender, decided.id, allow, nil, nil, not allow and "denied" or nil)
    api.setView(player, nil)
    api.notify(allow and ("Paired with computer #" .. decided.sender) or "Pairing denied", nil, "Steward")
    api.refreshAll()
  end
  return true
end

return M
