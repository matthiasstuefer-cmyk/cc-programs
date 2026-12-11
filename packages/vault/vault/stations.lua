-- vault's built-in stations extension: wired inventories that are not storage (a machine's chest, a farm's
-- output), set up at the terminal, with push, keep and import rules. This file holds the hooks; the saved
-- file is vault.stations_store, the pure rules vault.stations_logic, the item moves vault.stations_moves.
-- So far: exclusion from storage, the Stations tile and the status tick (keep, import, pushed protection,
-- fair shares, evacuation, notices, demand) and the screens (list, station, item picker, Push, Contents,
-- and the setup flow: New station with drop detection, confirm, Pick from list, naming, Rename, Relink).
--
-- Keys used here (all start with "@", so vault never takes items for them):
--   @stations   the Stations tile in the normal view, opens the view
local storage = require("cc_storage_terminal.storage_index")
local store = require("vault.stations_store")
local logic = require("vault.stations_logic")
local moves = require("vault.stations_moves")
local keeperLib = require("vault.stock_keeper")
local safe = require("vault.safe_results")

local M = { name = "stations" }

local TILE = "@stations"

local MAX_MOVES = 16 -- moves per tick: one item kind into or out of one station (spec "Constraints")
local MAX_PROBLEM_LINES = 3 -- problem lines of one notice; the rest is "and N more problems"
M.MAX_MOVES = MAX_MOVES
M.CALL_BUDGET = 128 -- peripheral calls per tick (list, size, pushItems, pullItems): reads and moves together; read at each tick
local MIN_CALL_BUDGET = 8 -- below this a tick could not read a station and move anything: a lower setting is raised to it
M.MIN_CALL_BUDGET = MIN_CALL_BUDGET
assert(M.CALL_BUDGET >= MIN_CALL_BUDGET, "stations: CALL_BUDGET must be at least " .. MIN_CALL_BUDGET)

local function callBudget()
  return math.max(MIN_CALL_BUDGET, M.CALL_BUDGET)
end

local REFUSED_TEXT = "Station does not accept this item"
local FULL_TEXT = "Station is full"
local UNSAVED_TEXT = "Pushed items are not protected on disk until the file can be saved"

local api
local saved -- the loaded stations file (vault.stations_store); nil after a failed prepare: guard every use
local notice -- one line shown at start when the file could not be used, else nil
local resetScreens -- defined with the screens: drops every player's screen and the setup window
local keeper -- vault.stock_keeper state: the back-off of the notices
local runtime -- what the last ticks found, in memory only (see resetRuntime)

local function resetRuntime()
  keeper = keeperLib.new()
  runtime = {
    have = {}, -- [stationId] = { [plainKey] = count } from the last list, adjusted by this tick's moves
    missing = {}, -- [stationId] = true while its inventory cannot be read
    full = {}, -- [stationId] = true after a top-up found it full, until its list shows a free slot
    size = {}, -- [stationId] = slots of the chest, read when it was found full
    fullKeys = {}, -- [stationId] = { [plainKey] = have } kinds a top-up found no room for, with what the station held then (full is per kind)
    fullOccupied = {}, -- [stationId] = occupied slots when it was found full (frees show without its size)
    evacLater = {}, -- [stationId] = { [kindId] = retry refusals in a row } (a "storage full" on a stale index)
    evacFails = {}, -- [stationId] = consecutive evacuation passes that had to retry
    evacPasses = {}, -- [stationId] = completed evacuation passes whose end read still found items to move
    refusedNoticed = {}, -- [stationId] = { [plainKey] = true } refusal notice posted, until the refusal clears
    reasons = {}, -- [stationId] = { [plainKey] = why the keep is not met }
    keyCursor = {}, -- [plainKey] = fairShares cursor
    nextId = nil, -- the station the next tick starts with (round robin under the move bound)
    evacNoticed = {}, -- [stationId] = true once its "Moving n items" notice was posted
    evacSkipped = {}, -- [stationId] = { [kindId] = true (storage refused) | "failed" (kept failing) } kinds given up on
    kindCursor = {}, -- [stationId] = id of the last item kind served; importing/evacuating resumes after it
    unsavedPushed = {}, -- [stationId] = { [plainKey] = n } pushed protection that could not be saved
    partial = {}, -- [stationId] = { [plainKey] = since } keeps short only by "Only N spare in storage"
    now = 0, -- the last tick's clock
  }
end
resetRuntime()

local MAX_NAMES = 256
local MAX_NAME_LENGTH = 128

-- The one way this extension sets its excluded names.
local function setExcluded(names)
  api.setExcluded(names)
end

-- A read-only stand-in for a store that could not be loaded: every use sees "not usable", never nil.
local function stubStore()
  return {
    path = store.PATH, stations = {}, extraExcluded = {}, nextId = 1, readOnly = true, mode = "garbled",
    problem = "stations file could not be loaded",
  }
end

-- Every inventory name a loaded file keeps out of storage: its stations' and the entries it had to skip.
local function namesOf(loaded)
  local list = {}
  for _, station in ipairs(loaded.stations) do
    list[#list + 1] = station.peripheral
  end
  for _, name in ipairs(loaded.extraExcluded) do
    list[#list + 1] = name
  end
  return list
end

-- Fail-closed fallback when store.load raised: the peripheral names of the saved file, read without the
-- store module (a bug there must not decide what counts as storage). Only strings of 1 to 128 characters,
-- at most 256 of them; everything under pcall.
local function readNamesDirect()
  local names, seen = {}, {}
  pcall(function()
    -- The same file-or-backup choice as the store (save_file.read), with its own check of the text. A newer
    -- file is used whatever its shape; when its stations are in a shape this code does not know, the names
    -- come from the older backup (save_file.readBackup), as the store does.
    local saveFile = require("vault.save_file")
    local function check(text)
      local ok, value = pcall(textutils.unserialize, text)
      if ok and type(value) == "table" and (type(value.stations) == "table" or saveFile.isNewer(value, store.VERSION)) then
        return value
      end
      return nil
    end
    local data = saveFile.read(store.PATH, check)
    if type(data) == "table" and type(data.stations) ~= "table" and saveFile.isNewer(data, store.VERSION) then
      data = saveFile.readBackup(store.PATH, check)
    end
    if type(data) ~= "table" or type(data.stations) ~= "table" then return end
    for _, station in ipairs(data.stations) do
      local name = type(station) == "table" and station.peripheral or nil
      if type(name) == "string" and #name >= 1 and #name <= MAX_NAME_LENGTH and not seen[name] and #names < MAX_NAMES then
        seen[name] = true
        names[#names + 1] = name
      end
    end
  end)
  return names
end

-- Runs before vault's first scan: the stations' inventories must not be in the first index. A newer file
-- keeps its names excluded, and so do entries the file loader had to skip (store.extraExcluded) (it is unknown what its rules would do, but the chests are still not storage);
-- a garbled one falls back to its backup (save_file.read); only when both are unusable are no names known,
-- so nothing is excluded until it is fixed. If the store module itself
-- raises, the names are read straight from the file: never fail open.
function M.prepare(vaultApi)
  api = vaultApi
  resetRuntime()
  resetScreens()
  saved = stubStore()
  notice = nil
  local ok, result = pcall(function()
    local loaded = store.load(store.PATH)
    return { saved = loaded, names = namesOf(loaded) }
  end)
  if not ok then
    local names, seen = {}, {}
    for _, list in ipairs({ readNamesDirect() }) do
      for _, name in ipairs(list) do
        if not seen[name] and #names < MAX_NAMES then
          seen[name] = true
          names[#names + 1] = name
        end
      end
    end
    setExcluded(names)
    if #names > 0 then
      print("Stations: could not read the stations file (" .. tostring(result) .. ") (stations are off, "
        .. #names .. " station chest(s) stay out of storage)")
      notice = "Stations are off until the file is fixed"
    else
      print("Stations: could not read the stations file (" .. tostring(result) .. "). Stations are off and no station names"
        .. " could be read: station chests count as storage until the file is fixed")
      notice = "Stations are off and no station names could be read: station chests count as storage until the file is fixed"
    end
    return
  end
  saved = result.saved
  setExcluded(result.names)
  if saved.mode == "newer" and saved.namesFromBackup then
    print("Stations: " .. saved.problem .. " (read-only, rules are off)")
    notice = "Stations file is from a newer vault: station chests from its backup stay excluded; rules are off"
  elseif saved.mode == "newer" then
    print("Stations: " .. saved.problem .. " (read-only, station chests stay out of storage)")
    notice = "Stations file is from a newer vault: nothing is moved or saved, station chests stay out of storage"
  elseif saved.mode == "garbled" then
    print("Stations: " .. saved.problem .. " (stations are off)")
    notice = "Stations are off until the file is fixed"
  elseif saved.problem then
    print("Stations: " .. saved.problem)
    notice = saved.problem
  end
  if saved.backup then
    -- A garbled file (or a crash between save's two moves) was read from its backup: the stations named
    -- there are excluded and run as usual; the next save writes a good file and keeps the backup.
    local text = saved.mainBad and ("Stations file could not be read: using its backup " .. saved.backup.when)
      or ("Stations file was missing: using its backup " .. saved.backup.when .. "; the latest change may be lost")
    print("Stations: " .. text)
    notice = notice and (text .. "\n" .. notice) or text
  end
end

function M.init(vaultApi)
  api = vaultApi
  if notice then
    api.notify(notice, colors.orange, "Stations")
  end
end

function M.tiles(player)
  return { { name = "minecraft:barrel", key = TILE, label = "Stations" } }
end

-- Helpers ---------------------------------------------------------------------------------------------

local function usable()
  return api ~= nil and saved ~= nil and saved.mode == "ok"
end

local function zero()
  return 0
end

local function countOf(key)
  return storage.count(api.getIndex(), key)
end

local function pretty(key)
  return storage.prettyName(key)
end

-- "Station <id>" for a station whose name is not usable text (an empty or non-string name from a newer file).
local function displayName(station)
  local name = station.name
  if type(name) ~= "string" or name == "" then
    return "Station " .. tostring(station.id)
  end
  return name
end

-- The station as the start of a sentence: Station "Smelter", or Station 1 for the fallback name (which
-- already says Station). Use it for every message that names a station first; displayName alone after a
-- word like "from" or "to".
local function refText(station)
  local name = station.name
  if type(name) ~= "string" or name == "" then
    return displayName(station)
  end
  return 'Station "' .. name .. '"'
end

local function sortedKeys(tbl)
  local keys = {}
  for key in pairs(tbl) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys
end

local function size(tbl)
  local n = 0
  for _ in pairs(tbl) do
    n = n + 1
  end
  return n
end

local function firstLine(err)
  return string.match(tostring(err), "^[^\r\n]*")
end

local function hasImport(station)
  return station.import.all or next(station.import.items) ~= nil
end

-- A station is listed (one list() per tick) only when something needs it: a keep, an import rule, a pushed
-- amount to protect, or the evacuation of a chest that was storage.
local function isActive(station)
  return station.evacuating == true or next(station.keep) ~= nil or hasImport(station)
    or next(station.pushed) ~= nil or next(runtime.unsavedPushed[station.id] or {}) ~= nil
end

-- Pushed protection: what the file says, joined (max per kind) with what could not be saved yet.
local function protectedPushed(station, key)
  local extra = runtime.unsavedPushed[station.id]
  return math.max(station.pushed[key] or 0, extra and extra[key] or 0)
end

local function mergedPushed(station)
  local out = {}
  for key, n in pairs(station.pushed) do
    out[key] = n
  end
  for key, n in pairs(runtime.unsavedPushed[station.id] or {}) do
    out[key] = math.max(out[key] or 0, n)
  end
  return out
end

-- One tick's work: the move budget, the call budget, the notices and whether anything moved.
local function newContext(now)
  return {
    now = now, budget = MAX_MOVES, calls = moves.newBudget(callBudget()), infos = {}, problems = {},
    problemKeys = {}, moved = false, attempts = {}, progress = {},
  }
end

-- Spends one move. At zero moves or zero calls left, the station the tick stopped in is remembered
-- (ctx.cut).
local function spend(ctx, station)
  if ctx.budget <= 0 or ctx.calls.left <= 0 then
    ctx.cut = ctx.cut or station
    return false
  end
  ctx.budget = ctx.budget - 1
  ctx.attempts[station.id] = (ctx.attempts[station.id] or 0) + 1
  return true
end

-- A notice for a problem, once: queued unless its back-off runs (stock_keeper: 5 minutes, or countFn(key)
-- changed). finish posts the first MAX_PROBLEM_LINES and starts their back-off; the others come next tick.
-- onPost (optional) runs when the line was really posted.
local function noticeOnce(ctx, key, countFn, text, onPost)
  if ctx.problemKeys[key] or keeperLib.backoffActive(keeper, key, countFn, ctx.now) then
    return
  end
  ctx.problemKeys[key] = true
  ctx.problems[#ctx.problems + 1] = { key = key, count = countFn(key), text = text, onPost = onPost }
end

local function endBackoff(key)
  keeper.backoff[key] = nil
end

-- Posts the tick's notices as one (the status has one notice slot) and rescans once if anything moved.
local function finish(ctx)
  local lines = {}
  local shownInfos = math.min(#ctx.infos, MAX_PROBLEM_LINES)
  for position = 1, shownInfos do
    lines[#lines + 1] = ctx.infos[position]
  end
  if #ctx.infos > shownInfos then
    lines[#lines + 1] = "and " .. (#ctx.infos - shownInfos) .. " more"
  end
  local shown = math.min(#ctx.problems, MAX_PROBLEM_LINES)
  for position = 1, shown do
    local problem = ctx.problems[position]
    lines[#lines + 1] = problem.text
    keeperLib.failed(keeper, problem.key, problem.count, ctx.now)
    if problem.onPost then
      problem.onPost()
    end
  end
  local more = #ctx.problems - shown
  if more > 0 then
    lines[#lines + 1] = "and " .. more .. (more == 1 and " more problem" or " more problems")
  end
  if #lines > 0 then
    api.notify(table.concat(lines, "\n"), colors.orange, "Stations")
  end
  if ctx.moved then
    api.afterChange()
  end
end

-- An error inside one station's work: one notice for that station, the others carry on.
local function internalError(ctx, station, err)
  noticeOnce(ctx, station.id .. ":internal", zero, displayName(station) .. ": internal error: " .. firstLine(err))
end

-- The item kinds of a list() result (same name and nbt = one kind, as in storage), sorted by id, each with
-- its slots in order: { id, name, nbt (nil for a plain stack), plain, slots, total }.
local function kindsOf(list)
  local byId, out = {}, {}
  for slot, item in pairs(list) do
    local nbt = item.nbt
    if nbt == "" then
      nbt = nil
    end
    local id = item.name .. "\0" .. (nbt or "")
    local kind = byId[id]
    if not kind then
      kind = { id = id, name = item.name, nbt = nbt, plain = nbt == nil, slots = {}, total = 0 }
      byId[id] = kind
      out[#out + 1] = kind
    end
    kind.slots[#kind.slots + 1] = slot
    kind.total = kind.total + item.count
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  for _, kind in ipairs(out) do
    table.sort(kind.slots)
  end
  return out
end

-- The kinds after the cursor first, then the rest (a ring over the sorted ids): a tick that was cut resumes
-- where it stopped, so kinds late in the order get their turn.
local function afterCursor(kinds, cursor)
  if cursor == nil then
    return kinds
  end
  local out, before = {}, {}
  for _, kind in ipairs(kinds) do
    if kind.id > cursor then
      out[#out + 1] = kind
    else
      before[#before + 1] = kind
    end
  end
  for _, kind in ipairs(before) do
    out[#out + 1] = kind
  end
  return out
end

-- Pushed protection can only shrink: what the list shows is the ceiling. Saves only when it changed or
-- when an earlier save failed (then every tick tries again). A failed save leaves the old (larger)
-- protection in place, which is the safe side, and says so once.
local function shrinkPushed(ctx, station, have)
  local id = station.id
  local current = mergedPushed(station)
  if next(current) == nil then
    runtime.unsavedPushed[id] = nil
    return
  end
  local shrunk, changed = logic.shrinkPushed(current, function(key) return have[key] or 0 end)
  local unsaved = runtime.unsavedPushed[id]
  if not changed and not unsaved then
    return
  end
  local ok, message = store.setPushed(saved, id, shrunk)
  if ok then
    runtime.unsavedPushed[id] = nil
    return
  end
  if unsaved then
    runtime.unsavedPushed[id] = shrunk
    message = UNSAVED_TEXT
  end
  noticeOnce(ctx, id .. ":save", zero, message)
end

-- Pulls what the import rules allow out of one station. spendMove() says whether another kind may be moved.
-- Returns { imported, skipped (kept back only because it was pushed), refused (storage said no), cut }.
local function importStation(ctx, station, list, have, spendMove)
  local result = { imported = 0, skipped = 0, refused = false, cut = false, retry = false }
  if not hasImport(station) then
    return result
  end
  local id = station.id
  local index = api.getIndex()
  local cursor = runtime.kindCursor[id]
  local last = cursor
  for _, kind in ipairs(afterCursor(kindsOf(list), cursor)) do
    local key = kind.plain and storage.plainKey(kind.name) or nil
    local amount = 0
    if kind.plain then
      if station.import.all or station.import.items[key] == true then
        local total = have[key] or 0
        local pushed = protectedPushed(station, key)
        amount = logic.importAmount(total, station.keep[key], pushed)
        local byKeep = math.min(total, station.keep[key] or 0)
        local byPushed = math.min(total, pushed)
        result.skipped = result.skipped + math.max(0, byPushed - byKeep)
      end
    elseif station.import.all then
      amount = kind.total -- variants have no rules: imported under Everything only
    end
    if amount > 0 then
      if not spendMove() then
        result.cut = true
        break
      end
      local left, movedKind, outOfCalls = amount, 0, false
      for _, slot in ipairs(kind.slots) do
        if left <= 0 then
          break
        end
        local item = list[slot]
        local moved, reason, fresh = moves.pull(index, station.peripheral, slot, item, math.min(left, item.count), ctx.calls)
        movedKind = movedKind + moved
        left = left - moved
        if reason ~= nil then
          -- "Storage is full" is a fact only on a fresh index; after other moves of the tick it is a retry.
          result.refused = result.refused or (reason == "storage full" and fresh)
          result.retry = result.retry or (reason == "storage full" and not fresh)
          outOfCalls = reason == "budget"
          break
        end
      end
      result.imported = result.imported + movedKind
      if key then
        have[key] = math.max(0, (have[key] or 0) - movedKind)
      end
      if outOfCalls then
        ctx.cut = ctx.cut or station
        result.cut = true
        break
      end
    end
    last = kind.id
  end
  runtime.kindCursor[id] = result.cut and last or nil
  return result
end

local EVAC_LATER_LIMIT = 10 -- retry refusals of one kind in a row (no move between) before it counts as "storage is full"
local EVAC_PASS_LIMIT = 10 -- completed passes that still find items to move before evacuation stops (items keep arriving)
local EVAC_FAILS_BEFORE_NOTICE = 3 -- consecutive evacuation passes that had to retry before the notice
local EVAC_REASON_TEXT = {
  error = "a storage chest did not answer",
  missing = "the station could not be reached",
  amount = "an item amount was refused",
}

-- Moves a chest that was storage back into storage, all kinds (any nbt), inside the tick's budgets; runs
-- before any rule on the station. A pass goes over the kinds in id order; one tick may not get through them
-- (MAX_MOVES, the call budget), then the next tick goes on after the last kind served (kindCursor) and the
-- pass ends at the last kind, never wrapping around within a tick; the next pass starts from the first kind.
-- At the end of a pass a fresh list() decides: the flag is cleared only when the chest holds nothing but
-- kinds given up on (storage refused them, or they kept failing / retrying EVAC_LATER_LIMIT times), which
-- stay, with one final notice, or after EVAC_PASS_LIMIT completed passes that still found items (they keep
-- arriving). Anything else left, a failed or missing station, or a cut tick, keeps the flag and tries again.
local function evacuateStation(ctx, entry)
  local station, list = entry.station, entry.list
  local id = station.id
  local kinds = kindsOf(list)
  if not runtime.evacNoticed[id] then
    runtime.evacNoticed[id] = true
    local items = 0
    for _, kind in ipairs(kinds) do
      items = items + kind.total
    end
    if items > 0 then
      ctx.infos[#ctx.infos + 1] = "Moving " .. items .. " items from " .. displayName(station) .. " to storage"
    end
  end
  local skipped = runtime.evacSkipped[id]
  if not skipped then
    skipped = {}
    runtime.evacSkipped[id] = skipped
  end
  -- later[kindId]: retry refusals in a row (0 for a kind that moved some and then had to retry); a kind
  -- with an entry waits for its retry, so the pass cannot end the evacuation.
  local later = runtime.evacLater[id]
  if not later then
    later = {}
    runtime.evacLater[id] = later
  end
  local index = api.getIndex()
  local complete, retry, failReason = true, false, nil
  local cursor = runtime.kindCursor[id]
  local last = cursor
  for _, kind in ipairs(kinds) do
    if cursor ~= nil and kind.id <= cursor then
      -- served earlier in this pass
    elseif skipped[kind.id] then
      last = kind.id
    elseif not spend(ctx, station) then
      complete = false
      break
    else
      local movedKind, why = 0, nil
      for _, slot in ipairs(kind.slots) do
        local item = list[slot]
        local moved, reason, fresh = moves.pull(index, station.peripheral, slot, item, item.count, ctx.calls)
        movedKind = movedKind + moved
        if reason ~= nil then
          why = reason
          if reason == "storage full" and not fresh then
            why = "retry" -- the index was stale: storage may still have room, ask again next pass
          end
          break
        end
      end
      if movedKind > 0 then
        later[kind.id] = nil -- it moves: its retries start over
        ctx.moved = true
        ctx.progress[id] = true
        if kind.plain then
          local key = storage.plainKey(kind.name)
          entry.have[key] = math.max(0, (entry.have[key] or 0) - movedKind)
        end
      end
      if why == "budget" then
        ctx.cut = ctx.cut or station
        complete = false
        break
      elseif why == "storage full" then
        skipped[kind.id] = true
        later[kind.id] = nil
      elseif why == "retry" then
        -- Counted per kind, not per tick or pass: a kind that moved nothing EVAC_LATER_LIMIT times in a row,
        -- each time on a stale index (something else keeps moving first, a hopper-fed kind), is given up on.
        -- Not a failure: no notice until then.
        later[kind.id] = movedKind > 0 and 0 or (later[kind.id] or 0) + 1
        if later[kind.id] >= EVAC_LATER_LIMIT then
          skipped[kind.id] = true
          later[kind.id] = nil
        end
      elseif why ~= nil then
        -- error, missing, bad amount: not a refusal. The kind stays pending (the pass may end in a later tick
        -- and must not leave it behind silently) and is tried again; failing EVAC_LATER_LIMIT times in a row
        -- without moving anything, it is given up on (skipped[kind.id] = "failed", its own final notice).
        -- The label of a kind given up on follows the cause of its last refusal: "failed" here, true for
        -- storage full. The tick it is given up on is not a retry (no "will keep trying" for it).
        later[kind.id] = movedKind > 0 and 0 or (later[kind.id] or 0) + 1
        if later[kind.id] >= EVAC_LATER_LIMIT then
          skipped[kind.id] = "failed"
          later[kind.id] = nil
        else
          retry = true
          failReason = failReason or why
        end
      end
      last = kind.id
    end
  end
  runtime.kindCursor[id] = (not complete) and last or nil
  if retry then
    -- Three passes in a row that had to retry: say so once (back-off), and keep trying.
    runtime.evacFails[id] = (runtime.evacFails[id] or 0) + 1
    if runtime.evacFails[id] >= EVAC_FAILS_BEFORE_NOTICE then
      noticeOnce(ctx, id .. ":evac", zero, "Could not empty " .. displayName(station) .. ": "
        .. (EVAC_REASON_TEXT[failReason] or tostring(failReason)) .. "; will keep trying")
    end
    return
  end
  if not complete then
    return
  end
  -- The end of a pass. Whether the evacuation is over is decided by a fresh list() of the chest, never by
  -- the cursor or this tick's bookkeeping: it ends only when nothing is left but kinds already given up on
  -- (skipped). A kind that failed or was cut off, or items that arrived during the pass, keep it going: the
  -- next tick starts a new pass from the first kind. An unreadable chest (or no call left) decides nothing.
  -- A chest that keeps receiving items (a hopper, a farm) is never empty: after EVAC_PASS_LIMIT completed
  -- passes that still found items to move, the evacuation stops and the station's rules take over.
  local now = moves.read(station.peripheral, false, ctx.calls)
  if now == nil then
    ctx.cut = ctx.cut or station -- the station is not done: rotation comes back to it
    return
  end
  local stay, failed, remaining = 0, 0, false
  for _, kind in ipairs(kindsOf(now)) do
    if not skipped[kind.id] then
      remaining = true
    elseif skipped[kind.id] == "failed" then
      failed = failed + kind.total
    else
      stay = stay + kind.total
    end
  end
  if remaining then
    runtime.evacPasses[id] = (runtime.evacPasses[id] or 0) + 1
    if runtime.evacPasses[id] < EVAC_PASS_LIMIT then
      return
    end
  end
  local ok, message = store.setEvacuating(saved, id, false)
  if not ok then
    noticeOnce(ctx, id .. ":save", zero, message)
    return
  end
  runtime.evacNoticed[id], runtime.evacSkipped[id], runtime.evacFails[id], runtime.evacLater[id] = nil, nil, nil, nil
  runtime.evacPasses[id] = nil
  endBackoff(id .. ":evac")
  if stay > 0 then
    ctx.infos[#ctx.infos + 1] = "Storage is full: " .. stay .. " items stay in " .. displayName(station)
      .. ". Add storage space, then an import rule can move them."
  end
  if failed > 0 then
    ctx.infos[#ctx.infos + 1] = "Could not empty " .. displayName(station) .. ": " .. failed
      .. " items stay in it. An import rule can move them."
  end
  if remaining then
    ctx.infos[#ctx.infos + 1] = displayName(station)
      .. ": items keep arriving (hopper or farm?); stopped emptying it, its rules now run"
  end
end

-- A station whose inventory cannot be read: no moves, protection frozen, one notice until it is back.
local function markMissing(ctx, station)
  runtime.missing[station.id] = true
  noticeOnce(ctx, station.id .. ":missing", zero, refText(station)
    .. " is missing: check its chest and cable, or pick it again with Relink in the Stations view")
end

local function occupied(list)
  return size(list)
end

-- The station has room again: its full flag and the kinds found full are forgotten.
local function clearFull(id)
  runtime.full[id], runtime.fullKeys[id], runtime.fullOccupied[id] = nil, nil, nil
  endBackoff(id .. ":full")
end

-- Bookkeeping for a station whose list was read: back again, room again, shrunk protection.
local function markPresent(ctx, entry)
  local station, list = entry.station, entry.list
  local id = station.id
  if runtime.missing[id] then
    runtime.missing[id] = nil
    endBackoff(id .. ":missing")
  end
  if runtime.full[id] then
    -- A free slot: against its size when that is known, else fewer occupied slots than when it was found full.
    local slots, was, now = runtime.size[id], runtime.fullOccupied[id], occupied(list)
    if (slots and now < slots) or (slots == nil and was and now < was) then
      clearFull(id)
    end
  end
  shrinkPushed(ctx, station, entry.have)
end

-- True when the station has no free slot left (so an item that did not fit really has no room). With its
-- size unknown the move's own report is trusted.
local function isFull(station, calls)
  local list, slots = moves.read(station.peripheral, true, calls)
  if list == nil then
    return false
  end
  return slots == nil or occupied(list) >= slots
end

-- A top-up that moved less than granted: reads the station again to tell "full" (no free slot; remembers
-- its size for the reset and posts the notice once) from "room" (it has free slots: a stale index, or the
-- station refuses the item). nil when it cannot be read, "budget" when the tick has no calls left for it.
local function markFull(ctx, station, key, have)
  if ctx.calls.left < 2 then
    return "budget"
  end
  local id = station.id
  local list, slots = moves.read(station.peripheral, true, ctx.calls)
  if list == nil then
    return nil
  end
  if slots ~= nil and occupied(list) < slots then
    return "room"
  end
  runtime.full[id] = true
  runtime.size[id] = slots
  runtime.fullOccupied[id] = occupied(list)
  runtime.fullKeys[id] = runtime.fullKeys[id] or {}
  runtime.fullKeys[id][key] = have or 0 -- what it holds now: a lower have later means the stack shrank and room may be back
  noticeOnce(ctx, id .. ":full", zero, refText(station)
    .. " is full: take something out, or lower what it keeps")
  return "full"
end

-- True while a top-up of the key is pointless: the station is full with its size known, and either holds
-- none of the key (no partial stack to fill, no free slot) or a push of it was already refused as full.
-- Full is per kind: a partial stack of another kind can still be topped up. A refusal is only held against the
-- kind while it holds as much as when it was refused: a machine taking from the stack frees room.
local function blockedByFull(id, key, have)
  if runtime.full[id] ~= true or runtime.size[id] == nil then
    return false
  end
  local current = have or 0
  local refusedAt = (runtime.fullKeys[id] or {})[key]
  return current <= 0 or (refusedAt ~= nil and current >= refusedAt)
end

-- The stations of `list` in a ring, so the one `firstId` names (or the next higher id) comes first.
local function rotate(list, firstId, idOf)
  if firstId == nil or #list < 2 then
    return list
  end
  local start = 1
  for position, item in ipairs(list) do
    if idOf(item) >= firstId then
      start = position
      break
    end
    start = position + 1
  end
  local out = {}
  for step = 0, #list - 1 do
    out[#out + 1] = list[(start - 1 + step) % #list + 1]
  end
  return out
end

-- Works out what every station may take of each plain key it keeps (fair shares of the spare stock) and
-- records why a keep stays unmet. Posts the "nothing to spare" notices.
local function planKeeps(ctx, ready)
  local needs = {}
  for _, entry in ipairs(ready) do
    entry.grants, entry.reasons, entry.partial = {}, {}, {}
    local id = entry.station.id
    for key, want in pairs(entry.station.keep) do
      local missing = want - (entry.have[key] or 0)
      if missing > 0 then
        needs[key] = needs[key] or {}
        table.insert(needs[key], { id = id, need = missing, entry = entry })
      else
        endBackoff(id .. ":keep:" .. key)
      end
    end
  end
  for _, key in ipairs(sortedKeys(needs)) do
    local list = needs[key]
    local supply = api.spare(key)
    local plain = {}
    for _, item in ipairs(list) do
      plain[#plain + 1] = { id = item.id, need = item.need }
    end
    local grants, cursor = logic.fairShares(supply, plain, runtime.keyCursor[key])
    runtime.keyCursor[key] = cursor
    for _, item in ipairs(list) do
      local entry, station = item.entry, item.entry.station
      entry.grants[key] = grants[item.id] or 0
      if supply == 0 then
        entry.reasons[key] = "Nothing to spare in storage"
        -- the back-off ends when the spare count changes, not when the plain count wobbles
        noticeOnce(ctx, station.id .. ":keep:" .. key, function() return api.spare(key) end, refText(station) .. " wants "
          .. item.need .. " more " .. pretty(key) .. " but storage has none to spare: add some, or lower the keep")
      elseif entry.grants[key] < item.need then
        entry.reasons[key] = "Only " .. supply .. " spare in storage"
        entry.partial[key] = true
      end
    end
  end
end

-- Keeps first (topping up from storage), then the import rules, for one station. false when a budget ran
-- out before the station was done.
local function serveStation(ctx, entry)
  local station = entry.station
  local id = station.id
  local index = api.getIndex()
  local grants, reasons = entry.grants or {}, entry.reasons or {}
  -- A station found full stays full until its list shows a free slot (markPresent clears the flag then).
  -- Full is per kind (blockedByFull): with its size known, a kind it holds none of or that was refused is
  -- not tried; one it still holds a partial stack of is. With the size unknown every kind is tried (and
  -- clears the flag by moving its whole grant).
  local noticed = runtime.refusedNoticed[id]
  for key in pairs(noticed or {}) do
    if station.keep[key] == nil then
      noticed[key] = nil -- the keep is gone: its refusal is over
    end
  end
  for _, key in ipairs(sortedKeys(grants)) do
    local grant = grants[key]
    local refuseKey = id .. ":refuse:" .. key
    if grant > 0 then
      if blockedByFull(id, key, entry.have[key]) then
        reasons[key] = FULL_TEXT
      elseif keeperLib.backoffActive(keeper, refuseKey, zero, ctx.now) then
        reasons[key] = REFUSED_TEXT
      else
        if not spend(ctx, station) then
          return false
        end
        local moved, reason = moves.push(index, station.peripheral, key, grant, ctx.calls)
        if moved > 0 then
          ctx.moved = true
          ctx.progress[id] = true
          entry.have[key] = (entry.have[key] or 0) + moved
          if noticed then
            noticed[key] = nil -- it accepts the item again: a new refusal gets a new notice
          end
        end
        if reason == "budget" then
          ctx.cut = ctx.cut or station
          return false
        elseif reason == "full" or (reason == nil and moved > 0 and moved < grant) then
          -- The station took less than offered: full, unless the move's source was stale, or unless it
          -- has free slots and still refused the item.
          local state = markFull(ctx, station, key, entry.have[key])
          if state == "budget" then
            ctx.cut = ctx.cut or station
            return false
          elseif state == "full" then
            reasons[key] = FULL_TEXT
          elseif state == "room" and reason == "full" then
            reasons[key] = REFUSED_TEXT
            if noticed and noticed[key] then
              -- Already told: stay silent, but the retry just failed, so the back-off starts again.
              keeperLib.failed(keeper, refuseKey, 0, ctx.now)
            else
              noticeOnce(ctx, refuseKey, zero, refText(station) .. " does not accept " .. pretty(key)
                .. ": take it off its keep list", function()
                  runtime.refusedNoticed[id] = runtime.refusedNoticed[id] or {}
                  runtime.refusedNoticed[id][key] = true
                end)
            end
          end
        elseif reason == "error" then
          reasons[key] = "Could not move items"
        elseif reason == nil and moved >= grant and runtime.full[id] then
          -- A whole grant fitted: this kind has room again (the only way to know without the size); the
          -- flag goes when no kind is left that was found full.
          local keys = runtime.fullKeys[id]
          if keys then
            keys[key] = nil
          end
          if keys == nil or next(keys) == nil then
            clearFull(id)
          end
        end
      end
    end
  end
  if hasImport(station) then
    local result = importStation(ctx, station, entry.list, entry.have, function() return spend(ctx, station) end)
    if result.imported > 0 then
      ctx.moved = true
      ctx.progress[id] = true
    end
    if result.refused then
      noticeOnce(ctx, id .. ":storage", zero, "Storage is full: " .. refText(station)
        .. " could not give back all its items. Add a chest or free some space")
    end
    if result.cut then
      return false
    end
  end
  return true
end

-- Where the next tick starts: after the station the budget ran out in (its kind cursor remembers where it
-- was, and the stations behind it have waited), else at the first station that was not read for lack of
-- calls, else back at the start.
local function setNextStation(ctx, ready, firstUnread)
  local cut = ctx.cut
  if cut then
    for position, entry in ipairs(ready) do
      if entry.station.id == cut.id then
        local nextEntry = ready[position + 1] or ready[1]
        runtime.nextId = nextEntry.station.id
        return
      end
    end
  end
  runtime.nextId = firstUnread and firstUnread.id or nil
end

-- The status tick ---------------------------------------------------------------------------------------

function M.tick(now)
  if not usable() then
    return
  end
  runtime.now = now
  local active = {}
  for _, station in ipairs(saved.stations) do
    if isActive(station) then
      active[#active + 1] = station
    else
      -- Nothing is listed for it any more: forget what the last ticks found.
      local id = station.id
      runtime.have[id], runtime.missing[id], runtime.full[id], runtime.reasons[id] = nil, nil, nil, nil
      runtime.partial[id], runtime.kindCursor[id] = nil, nil
      runtime.fullKeys[id], runtime.fullOccupied[id], runtime.refusedNoticed[id] = nil, nil, nil
    end
  end
  if #active == 0 then
    return
  end
  local ctx = newContext(now)
  -- Round robin from the cursor; only as many stations are read as the call budget leaves room for (at
  -- most half of it, the rest is for moves). The ones not reached come first next tick.
  local ordered = rotate(active, runtime.nextId, function(station) return station.id end)
  local names = {}
  for position, station in ipairs(ordered) do
    if position > math.floor(callBudget() / 2) then
      break
    end
    names[#names + 1] = station.peripheral
  end
  local lists = moves.readMany(names, ctx.calls)

  local ready, firstUnread = {}, nil
  for _, station in ipairs(ordered) do
    local list = lists[station.peripheral]
    if list == nil then
      firstUnread = firstUnread or station
    elseif list == false then
      markMissing(ctx, station)
    else
      local entry
      local ok, err = pcall(function()
        entry = { station = station, list = list, have = moves.have(list) }
        runtime.have[station.id] = entry.have
        markPresent(ctx, entry)
      end)
      if ok then
        ready[#ready + 1] = entry
      else
        internalError(ctx, station, err)
      end
    end
  end

  -- Evacuation first, before any rule acts on that station.
  for _, entry in ipairs(ready) do
    if entry.station.evacuating then
      entry.evacuated = true
      local ok, err = pcall(evacuateStation, ctx, entry)
      if not ok then
        internalError(ctx, entry.station, err)
      end
    end
  end
  local serving = {}
  for _, entry in ipairs(ready) do
    if not entry.evacuated and not entry.station.evacuating then
      serving[#serving + 1] = entry
    else
      runtime.reasons[entry.station.id] = nil
      runtime.partial[entry.station.id] = nil
    end
  end
  local planned, planErr = pcall(planKeeps, ctx, serving)
  if not planned then
    noticeOnce(ctx, "stations:internal", zero, "Stations: internal error: " .. firstLine(planErr))
  end
  for _, entry in ipairs(serving) do
    local id = entry.station.id
    runtime.reasons[id] = entry.reasons or {}
    local since, partial = runtime.partial[id] or {}, {}
    for key in pairs(entry.partial or {}) do
      partial[key] = since[key] or now
    end
    runtime.partial[id] = partial
  end
  for _, entry in ipairs(serving) do
    local ok, result = pcall(serveStation, ctx, entry)
    if not ok then
      internalError(ctx, entry.station, result)
    elseif result == false then
      break
    end
  end
  setNextStation(ctx, ready, firstUnread)
  finish(ctx)
end

-- Import now / push / evacuate / state -------------------------------------------------------------------

-- "<station name>: internal error: <first line>" for the answer of an immediate action that raised.
local function internalText(stationId, err)
  local station = saved and store.find(saved, stationId)
  return (station and displayName(station) or "Station") .. ": internal error: " .. firstLine(err)
end

-- Fresh list() of one station for an immediate action: the station, or nil and the reason.
local function freshStation(stationId, calls)
  if not usable() then
    return nil, "Stations are off until the file is fixed"
  end
  local station = store.find(saved, stationId)
  if not station then
    return nil, "No such station"
  end
  local list = moves.read(station.peripheral, false, calls)
  if not list then
    return nil, refText(station) .. " is missing"
  end
  return station, list
end

local function importNowImpl(stationId)
  local ctx = newContext(os.epoch("utc") / 1000)
  local station, list = freshStation(stationId, ctx.calls)
  if not station then
    return nil, list
  end
  if station.evacuating then
    return nil, refText(station) .. " is still being emptied into storage"
  end
  if not hasImport(station) then
    return nil, refText(station) .. " has no import rule"
  end
  local have = moves.have(list)
  shrinkPushed(ctx, station, have)
  local result = importStation(ctx, station, list, have, function() return spend(ctx, station) end)
  if result.retry and not result.refused and not result.cut then
    -- "Full" was only a guess from an index that this very import made stale: look again with a fresh one.
    api.rescan()
    moves.rescanned(ctx.calls)
    local again = moves.read(station.peripheral, false, ctx.calls)
    if again then
      local haveAgain = moves.have(again)
      local second = importStation(ctx, station, again, haveAgain, function() return spend(ctx, station) end)
      result.imported = result.imported + second.imported
      result.skipped = second.skipped
      result.refused, result.cut = second.refused, second.cut
      have = haveAgain
    end
  end
  ctx.moved = result.imported > 0
  runtime.have[station.id] = have
  local text = "Imported " .. result.imported
  if result.skipped > 0 then
    text = text .. ", skipped " .. result.skipped .. " pushed"
  end
  if result.refused then
    text = text .. ", storage is full"
  end
  if result.cut then
    text = text .. ", more remain, run Import now again"
  end
  finish(ctx)
  return text
end

-- Runs the station's import rules now, like the tick would (a fresh list, the same code), up to 16 kinds
-- and one call budget. Returns a summary like "Imported 40, skipped 12 pushed", or nil and a reason.
function M.importNow(stationId)
  local ok, text, reason = pcall(importNowImpl, stationId)
  if ok then
    return text, reason
  end
  return nil, internalText(stationId, text)
end

-- Why a station cannot receive items now: nil when it can, else a line and a code ("missing", "evacuating",
-- "error"). One check shared by pushTo and canReceive.
local function receiveBlock(station, calls)
  local fresh, reason = freshStation(station.id, calls)
  if not fresh then
    return reason, reason == "Stations are off until the file is fixed" and "error" or "missing"
  end
  if station.evacuating then
    return refText(station) .. " is still being emptied into storage", "evacuating"
  end
  return nil
end

local function pushToImpl(stationId, key, amount)
  if not usable() then
    return 0, "Stations are off until the file is fixed", "error"
  end
  local station = store.find(saved, stationId)
  if not station then
    return 0, "No such station", "missing"
  end
  if not store.isPlainKey(key) then
    return 0, "Only plain items can be pushed", "refused"
  end
  if type(amount) ~= "number" or amount ~= math.floor(amount) or amount < 1 or amount > store.MAX_AMOUNT then
    return 0, "Amount must be a whole number from 1 to " .. store.MAX_AMOUNT, "refused"
  end
  local ctx = newContext(os.epoch("utc") / 1000)
  local blocked, blockCode = receiveBlock(station, ctx.calls)
  if blocked then
    return 0, blocked, blockCode
  end
  local pushed = mergedPushed(station)
  if pushed[key] == nil and size(pushed) >= store.MAX_RULES then
    return 0, refText(station) .. " already protects " .. store.MAX_RULES
      .. " pushed item kinds: take some out of it first", "refused"
  end
  local index = api.getIndex()
  local stock = storage.count(index, key) -- before the push: the index is rescanned after it
  local name = pretty(key)
  -- A push moves min(amount, stock - reserved): what queued crafts hold back stays in storage.
  local reserved = tonumber(api.reserved(key)) or 0
  local available = math.max(0, stock - math.max(0, reserved))
  if available <= 0 and stock > 0 then
    return 0, "All " .. stock .. " " .. name .. " in storage are reserved for queued crafts", "stock"
  end
  local moved, why = moves.push(index, station.peripheral, key, math.min(amount, available), ctx.calls)
  if moved > 0 then
    pushed[key] = math.min(store.MAX_AMOUNT, (pushed[key] or 0) + moved)
    local ok = store.setPushed(saved, stationId, pushed)
    if ok then
      runtime.unsavedPushed[stationId] = nil
    else
      runtime.unsavedPushed[stationId] = pushed -- import must still leave them alone
      api.notify(UNSAVED_TEXT, colors.orange, "Stations")
    end
    api.afterChange()
  end
  local bounded = why == "slots" or why == "budget"
  if moved < math.min(amount, available) and why ~= "error" and not bounded and isFull(station, ctx.calls) then
    return moved, refText(station) .. " is full: moved " .. moved .. " of " .. amount, "capacity"
  elseif why == "error" then
    return moved, "Could not push " .. name .. " to " .. displayName(station), "error"
  elseif bounded then
    return moved, "Pushed " .. moved .. " of " .. amount .. " " .. name .. " to " .. displayName(station) .. ": push again for the rest", "partial"
  elseif why == "full" and moved < math.min(amount, available) then
    -- It still has a free slot, so it is the item it refuses (not "storage has none").
    if moved == 0 then
      return 0, refText(station) .. " does not accept " .. name, "refused"
    end
    return moved, "Pushed " .. moved .. " of " .. amount .. " " .. name .. " to " .. displayName(station) .. ": it took no more", "refused"
  elseif moved == 0 then
    return 0, "No " .. name .. " in storage to push", "stock"
  elseif moved < amount then
    -- Say what really limited it: with reservations, the stock and how much of it was held back.
    local why2 = reserved > 0 and (": storage had " .. stock .. ", " .. math.min(reserved, stock) .. " of them reserved for queued crafts")
      or ": storage had no more"
    return moved, "Pushed " .. moved .. " of " .. amount .. " " .. name .. " to " .. displayName(station) .. why2, "stock"
  end
  return moved, "Pushed " .. moved .. " " .. name .. " to " .. displayName(station)
end

-- Pushes `amount` of a plain key from storage into the station now (a player's action). Returns the count
-- really moved, a line to show, and a code for a short or failed push: "capacity" (station full), "stock"
-- (storage had less than the index said), "missing" (no such station / disconnected), "evacuating",
-- "refused" (the station or a rule does not take it), "partial" (a bounded push: push again), "error".
-- nil when all moved. The pushed protection grows by what moved.
function M.pushTo(stationId, key, amount)
  local ok, moved, text, code = pcall(pushToImpl, stationId, key, amount)
  if ok then
    return moved, text, code
  end
  return 0, internalText(stationId, moved), "error"
end

-- Whether the station can receive items now (present and not being emptied). Returns true, or false, a
-- line and a code ("missing", "evacuating", "error"). One read call.
function M.canReceive(stationId)
  local ok, blocked, code = pcall(function()
    if not usable() then
      return "Stations are off until the file is fixed", "error"
    end
    local station = store.find(saved, stationId)
    if not station then
      return "No such station", "missing"
    end
    return receiveBlock(station, newContext(os.epoch("utc") / 1000).calls)
  end)
  if not ok then
    return false, internalText(stationId, blocked), "error"
  end
  if blocked then
    return false, blocked, code
  end
  return true
end

-- Whether the station's import rules take this plain key (the test the import tick uses).
function M.importsKey(stationId, key)
  if saved == nil then
    return false
  end
  local station = store.find(saved, stationId)
  return station ~= nil and (station.import.all or station.import.items[key] == true)
end

-- A station by id (a number) or by name (text, case-insensitive, whole name); nil when there is none.
function M.find(nameOrId)
  if saved == nil then
    return nil
  end
  if type(nameOrId) == "number" then
    return store.find(saved, nameOrId)
  elseif type(nameOrId) == "string" then
    local lower = string.lower(nameOrId)
    for _, station in ipairs(saved.stations) do
      if string.lower(station.name) == lower then
        return station
      end
    end
  end
  return nil
end

-- The stations in file order, as copies: { { id, name, peripheral, imports }, ... }.
function M.list()
  local out = {}
  for _, station in ipairs(saved and saved.stations or {}) do
    out[#out + 1] = { id = station.id, name = station.name, peripheral = station.peripheral, imports = hasImport(station) }
  end
  return out
end

-- Sets (n >= 1) or removes (n == 0) the keep rule of a plain key on a station. Returns true, or false and why.
function M.setKeepRule(stationId, key, n)
  if saved == nil then
    return false, "Stations are not available"
  end
  local ok, message
  if n == 0 then
    ok, message = store.removeKeep(saved, stationId, key)
  else
    ok, message = store.setKeep(saved, stationId, key, n)
  end
  if not ok then
    return false, message
  end
  if runtime.reasons[stationId] then
    runtime.reasons[stationId][key] = nil
  end
  api.afterChange()
  return true
end

local function evacuateImpl(stationId)
  local ctx = newContext(os.epoch("utc") / 1000)
  local station, list = freshStation(stationId, ctx.calls)
  if not station then
    return false, list
  end
  if not station.evacuating then
    return false, refText(station) .. " is not being emptied"
  end
  local entry = { station = station, list = list, have = moves.have(list) }
  runtime.have[station.id] = entry.have
  evacuateStation(ctx, entry)
  finish(ctx)
  return true
end

-- One evacuation pass at once (called right after a chest that was storage became a station). Returns
-- true when the pass ran, or false and a reason.
function M.evacuate(stationId)
  local ok, done, reason = pcall(evacuateImpl, stationId)
  if ok then
    return done, reason
  end
  return false, internalText(stationId, done)
end

-- What the last ticks found about one station, for the screens: { read (a tick has listed it), missing, full,
-- evacuating, have, reasons }; have and reasons are copies. nil for an unknown id.
function M.stationState(id)
  if saved == nil then
    return nil
  end
  local station = store.find(saved, id)
  if not station then
    return nil
  end
  local have, reasons = {}, {}
  for key, n in pairs(runtime.have[id] or {}) do
    have[key] = n
  end
  for key, text in pairs(runtime.reasons[id] or {}) do
    reasons[key] = text
  end
  return {
    read = runtime.have[id] ~= nil, missing = runtime.missing[id] == true, full = runtime.full[id] == true,
    evacuating = station.evacuating == true, have = have, reasons = reasons,
  }
end

-- The first problem of a station: "missing", "full" or "keep" (with the first unmet item's plain key), else
-- nil. A keep short only by "Only N spare in storage" is not counted until it has lasted as long as a notice
-- back-off.
local function problemInfo(station)
  local id = station.id
  if runtime.missing[id] then
    return "missing"
  elseif runtime.full[id] then
    return "full"
  end
  local since = runtime.partial[id] or {}
  for _, key in ipairs(sortedKeys(runtime.reasons[id] or {})) do
    if since[key] == nil or runtime.now - since[key] >= keeperLib.BACKOFF_SECONDS then
      return "keep", key
    end
  end
  return nil
end

-- The same as a short text for the status line, or nil.
local function problemOf(station)
  local kind = problemInfo(station)
  if kind == "missing" then
    return displayName(station) .. " is missing"
  elseif kind == "full" then
    return displayName(station) .. " is full"
  elseif kind == "keep" then
    return displayName(station) .. ": keep unmet"
  end
  return nil
end

-- One orange line while a station is missing, full or has a keep that cannot be met: the problem itself for
-- one, the count and the first for several.
function M.status()
  if not usable() then
    return {}
  end
  local count, first = 0, nil
  for _, station in ipairs(saved.stations) do
    local text = problemOf(station)
    if text then
      count = count + 1
      first = first or text
    end
  end
  if count == 0 then
    return {}
  end
  local text = count == 1 and ("Stations: " .. first) or ("Stations: " .. count .. " problems, first: " .. first)
  return { { text = text, color = colors.orange, sticky = true } }
end

-- Drops everything this module remembers about one station (call it when a station is removed): what the
-- ticks found, the pushed protection that could not be saved, the notices' back-offs. Its ids are not reused.
function M.forget(id)
  for _, tbl in pairs(runtime) do
    if type(tbl) == "table" then
      tbl[id] = nil
    end
  end
  if runtime.nextId == id then
    runtime.nextId = nil
  end
  local prefix = id .. ":"
  local stale = {}
  for key in pairs(keeper.backoff) do
    if string.sub(key, 1, #prefix) == prefix then
      stale[#stale + 1] = key
    end
  end
  for _, key in ipairs(stale) do
    keeper.backoff[key] = nil
  end
end

-- What the stations still want from storage: the sum over stations of max(0, keep - have), from the last
-- tick's lists (adjusted by its moves). A missing station or one being emptied counts 0, and so does a keep
-- the station cannot take (it refuses the item, or it is full for it).
function M.demand()
  local total = {}
  if not usable() then
    return total
  end
  for _, station in ipairs(saved.stations) do
    local have = runtime.have[station.id]
    if have and not runtime.missing[station.id] and not station.evacuating then
      local reasons = runtime.reasons[station.id] or {}
      for key, want in pairs(station.keep) do
        local missing = want - (have[key] or 0)
        local reason = reasons[key]
        if missing > 0 and reason ~= REFUSED_TEXT and reason ~= FULL_TEXT and not blockedByFull(station.id, key, have[key]) then
          total[key] = (total[key] or 0) + missing
        end
      end
    end
  end
  return total
end

-- Screens ---------------------------------------------------------------------------------------------
--
-- Everything the player sees under the Stations tile is one extension view (TILE) with one screen per
-- player, kept here (never in vault's views table, which only holds the view key). A screen is a table
-- registered by name:
--   render(player, query, st) -> entries, groups   the grid without the Back tile (added for every screen at
--                                                  column 9, row 1 of the first group: keep that cell
--                                                  free); groups is an array of { id, title, color }
--   click(player, key, button, shift, st)          a tile key (starts with "@stn", at most MAX_KEY long;
--                                                  a validated left or other button); parse it with
--                                                  parseKey and check it against the saved data
--   back(player, st)                               the Back tile; default: back to the list
--   leave(player, st)                              the screen ends (another screen, Back out of the view,
--                                                  terminal closed): drop timers and the like
-- st = { name, id, query, ... } is that player's state: `id` is the open station (the framework falls back
-- to the list when it no longer exists), `query` the last search text, the rest belongs to the screen. Enter
-- a screen with M.enter(player, name, fields); then call api.refreshPlayer(player).
-- An amount box answer arrives as terminal_request with key "@stn<action>:<id>:<plainKey>"; register
-- M.registerRequest("<action>", fn(player, station, plainKey, amount)) for it (station is validated, the
-- amount is a whole number from 1 to MAX_AMOUNT).
local screens = {} -- name -> screen
local requests = {} -- action -> fn
local current = {} -- [player] = st

local BACK = "@stnback"
local STACK_BUTTON = 1 -- CC's mouse_click numbering: 1 is left
local GRID_WIDTH = 9
local MAX_TOOLTIP = 120
local SET_PROMPT = "Keep at least"
local PUSH_PROMPT = "Push"
local DEFAULT_KEEP = 64
local DEFAULT_PUSH = 64
local HEAD_GROUP, KEEP_GROUP, IMPORT_GROUP, ACTION_GROUP, LIST_GROUP = "stn_head", "stn_keep", "stn_import", "stn_actions", "stn_list"
local PICK_GROUP, CONTENTS_GROUP = "stn_pick", "stn_contents"
local PUSH_HINT = "Pushed items stay in the station until they leave it"

function M.registerScreen(name, screen)
  screens[name] = screen
end

function M.registerRequest(action, fn)
  requests[action] = fn
end

local function warn(text)
  api.notify(text, colors.orange, "Stations")
  api.updateStatus()
end

local function clip(text)
  if #text > MAX_TOOLTIP then
    return string.sub(text, 1, MAX_TOOLTIP - 3) .. "..."
  end
  return text
end

-- "@stn<action>:<id>[:<rest>]" -> action, id, rest (rest nil when absent); nil for anything else. The id is a
-- positive integer of at most 9 digits; the action may be empty ("@stn:3" opens station 3). Nothing here says
-- the station exists.
local function parseKey(key)
  if type(key) ~= "string" or #key > storage.MAX_KEY then
    return nil
  end
  local action, idText, rest = string.match(key, "^@stn(%l*):([1-9]%d*)(.*)$")
  if not action or #idText > 9 then
    return nil
  end
  if rest == "" then
    return action, tonumber(idText), nil
  end
  if string.sub(rest, 1, 1) ~= ":" then
    return nil
  end
  return action, tonumber(idText), string.sub(rest, 2)
end

-- A key built from its parts, or nil when it would be longer than the terminal takes.
local function buildKey(action, id, rest)
  local key = "@stn" .. action .. ":" .. id .. (rest and (":" .. rest) or "")
  if #key > storage.MAX_KEY then
    return nil
  end
  return key
end

local function stationOf(id)
  if saved == nil then
    return nil
  end
  return store.find(saved, id)
end

local function itemId(key)
  return (storage.parseKey(key))
end

-- Leaves the player's current screen (calls its leave hook) and starts the named one.
function M.enter(player, name, fields)
  assert(screens[name] ~= nil, "unknown Stations screen: " .. tostring(name))
  local old = current[player]
  if old and screens[old.name] and screens[old.name].leave then
    pcall(screens[old.name].leave, player, old)
  end
  local st = fields or {}
  st.name = name
  st.query = st.query or (old and old.query) or ""
  current[player] = st
  return st
end

-- Drops the player's screen and view (Back out of the list, terminal closed).
local function leaveView(player)
  local old = current[player]
  if old and screens[old.name] and screens[old.name].leave then
    pcall(screens[old.name].leave, player, old)
  end
  current[player] = nil
  api.setView(player, nil)
end

-- The player's screen, started as the list when there is none; falls back to the list (true as 2nd result)
-- when its station no longer exists.
local function screenOf(player)
  local st = current[player]
  if st == nil then
    return M.enter(player, "list")
  end
  if st.id ~= nil and stationOf(st.id) == nil then
    return M.enter(player, "list"), true
  end
  return st
end

local function summaryOf(station)
  if saved.mode ~= "ok" then
    return "Rules unknown (file from a newer vault)" -- a newer file keeps no rules here: 0 would be a false answer
  end
  local keeps = size(station.keep)
  local imports = station.import.all and "everything" or tostring(size(station.import.items))
  return "Keeps " .. keeps .. ", imports " .. imports
end

local PROBLEM_WORDS = { missing = "Missing", full = "Full" }
local EVACUATING_TEXT = "Emptying into storage"

-- "Missing", "Full", "Keep unmet: <item>" or nil.
local function problemLine(station)
  local kind, key = problemInfo(station)
  if kind == "keep" then
    return "Keep unmet: " .. pretty(key)
  end
  return kind and PROBLEM_WORDS[kind] or nil
end

-- Reports a store refusal (read-only file, save failure) to everyone; nothing was changed.
local function refused(message)
  warn(tostring(message))
end

-- Defined with the setup flow further down.
local startSetup -- startSetup(player, st): New station
local relinkNow -- relinkNow(player, station, name): the confirmed Relink
local setupPick = {} -- render, click, back of the "pick" screen for the purposes "setup" and "relink"

local NEW = "@stnnew"
local RELINK_HINT = "Rebuilt cables? Use Relink to pick its new name"
local NEW_ICON = "minecraft:lime_dye"

-- A station whose inventory is not on the network now: what the ticks found, or (for a station no tick
-- lists, because it has no rules) a plain isPresent check, which makes no inventory call.
local function isMissing(station, state)
  if state and state.missing then
    return true
  end
  local ok, present = pcall(peripheral.isPresent, station.peripheral)
  return ok and present == false
end

-- The list of stations --------------------------------------------------------------------------------

screens.list = {
  render = function(player, query, st)
    local group = { id = LIST_GROUP, title = #saved.stations > 0 and "Stations" or "No stations yet" }
    local entries = {
      {
        name = NEW_ICON, key = NEW, count = 0, group = group.id, label = "New station",
        tooltip = { "Drop an item into a chest on the network to make it a station" },
      },
    }
    for _, station in ipairs(saved.stations) do
      local key = buildKey("", station.id)
      if key then
        local missing = isMissing(station, M.stationState(station.id))
        local problem = problemLine(station) or (missing and "Missing" or nil)
        local tooltip = {}
        if station.evacuating then
          tooltip[#tooltip + 1] = EVACUATING_TEXT
        end
        if problem then
          tooltip[#tooltip + 1] = problem
        end
        if missing then
          tooltip[#tooltip + 1] = RELINK_HINT
        end
        tooltip[#tooltip + 1] = summaryOf(station)
        entries[#entries + 1] = {
          name = "minecraft:chest", key = key, count = 0, group = group.id,
          label = displayName(station) .. (problem and " !" or ""), tooltip = tooltip,
        }
      end
    end
    return entries, { group }
  end,

  click = function(player, key, button, shift, st)
    if key == NEW then
      if button == STACK_BUTTON then
        startSetup(player, st)
      end
      return
    end
    local action, id, rest = parseKey(key)
    if action ~= "" or rest ~= nil or button ~= STACK_BUTTON or stationOf(id) == nil then
      return
    end
    M.enter(player, "station", { id = id })
    api.refreshPlayer(player)
  end,

  back = function(player, st)
    leaveView(player)
    api.refreshPlayer(player)
  end,
}

-- One station ------------------------------------------------------------------------------------------
--
-- The station screen is a head plus ordered sections (each one group of tiles), and its clicks go to one
-- handler per action, so a later task adds a section or an action with registerSection and
-- registerStationClick instead of editing the screen:
--   registerSection(name, build [, beforeName])   build(ctx) -> group, entries (group nil: nothing shown);
--                                                  ctx = { player, query, station, state, st }; new sections
--                                                  go last unless beforeName names one
--   registerStationClick(action, fn)              fn(player, station, rest, click) for a tile key
--                                                  "@stn<action>:<id>[:<rest>]" of the open station;
--                                                  click = { left, shift, armed, st }; return true when the
--                                                  handler already refreshed (otherwise the screen is
--                                                  refreshed only when Delete was armed or is now)
local sections = {} -- ordered { name, build }
local stationClicks = {} -- action -> fn

function M.registerSection(name, build, beforeName)
  local at = #sections + 1
  for i, section in ipairs(sections) do
    if section.name == name then
      table.remove(sections, i)
      break
    end
  end
  for i, section in ipairs(sections) do
    if section.name == beforeName then
      at = i
      break
    end
  end
  table.insert(sections, math.min(at, #sections + 1), { name = name, build = build })
end

function M.registerStationClick(action, fn)
  stationClicks[action] = fn
end

local function stationRefresh(player)
  api.refreshAll()
end

-- Deletes a station: the file, the exclusion (its chest is storage again), what the ticks remember; every
-- viewer's item list shows the chest's contents at once. True when it was deleted.
local function deleteStation(player, station)
  local id = station.id
  local ok, message = store.remove(saved, id)
  if not ok then
    refused(message)
    return false
  end
  M.forget(id)
  setExcluded(namesOf(saved))
  M.enter(player, "list")
  api.afterChange() -- reindex (the chest is storage again) and a fresh list for every viewer, this player's included
  return true
end

-- Opens the amount box whose answer arrives as "@stn<action>:<id>:<plainKey>" (see registerRequest).
local function openAmountPrompt(player, station, action, key, default, confirm)
  local amount = math.max(1, math.min(store.MAX_AMOUNT, default))
  local promptKey = buildKey(action, station.id, key)
  local ok, opened = false, false
  if promptKey then
    ok, opened = pcall(api.promptAmount, player, promptKey, amount, { confirm = confirm, item = itemId(key) })
  end
  if not ok or opened == false then
    warn("Cannot ask an amount for " .. pretty(key))
  end
end

local function openKeepPrompt(player, station, key)
  openAmountPrompt(player, station, "set", key, station.keep[key] or DEFAULT_KEEP, SET_PROMPT)
end

-- A line for everyone's status panel that is not a problem (a push that worked, an item now imported).
local function info(text)
  api.notify(text, colors.lightBlue, "Stations")
  api.updateStatus()
end

-- Whether the saved file can be changed; when not, the store's own refusal goes to the status panel.
local function editable()
  if saved.readOnly then
    refused("Cannot save stations: " .. tostring(saved.problem))
    return false
  end
  return true
end

local ADD_ITEM = "minecraft:lime_dye" -- the "+" tiles

-- Whether the Keep group is drawn: whenever the station can be edited (its "+" tile is always there), or
-- when a keep tile is shown (a file this vault cannot change still lists what it can read).
local function keepGroupVisible(station, tiles)
  return saved.mode == "ok" or #tiles > 0
end

-- Rules whose tile key would not fit the terminal's key limit (long keys from a file; the store refuses new
-- ones): they still apply, so the Actions group counts them.
local function hiddenRuleCount(station)
  local hidden = 0
  for key in pairs(station.keep) do
    if buildKey("keep", station.id, key) == nil then
      hidden = hidden + 1
    end
  end
  for key in pairs(station.import.items) do
    if buildKey("imp", station.id, key) == nil then
      hidden = hidden + 1
    end
  end
  return hidden
end

local function keepSection(ctx)
  local station, state, query = ctx.station, ctx.state, ctx.query
  local keeps = {}
  for _, key in ipairs(sortedKeys(station.keep)) do
    local tile = buildKey("keep", station.id, key)
    if tile and storage.matchesQuery(itemId(key), query) then
      local want, holds = station.keep[key], state.have[key] or 0
      local first
      if state.missing then
        first = "Keep " .. want .. ", station is missing"
      elseif not state.read then
        first = "Keep " .. want .. ", not checked yet"
      elseif holds < want then
        first = string.format("Keep %d, holds %d, missing %d", want, holds, want - holds)
      else
        first = string.format("Keep %d, holds %d", want, holds)
      end
      local tooltip = { first }
      if state.reasons[key] then
        tooltip[#tooltip + 1] = clip(state.reasons[key])
      end
      tooltip[#tooltip + 1] = "Click: change amount. Shift+click: remove"
      keeps[#keeps + 1] = { name = itemId(key), key = tile, count = want, group = KEEP_GROUP, tooltip = tooltip }
    end
  end
  if not keepGroupVisible(station, keeps) then
    return nil, {}
  end
  keeps[#keeps + 1] = {
    name = ADD_ITEM, key = buildKey("addkeep", station.id), count = 0, group = KEEP_GROUP, label = "+ Keep an item",
    tooltip = { "Pick an item, then the amount to keep in this station" },
  }
  return { id = KEEP_GROUP, title = "Keep" }, keeps
end

local function importSection(ctx)
  local station, query = ctx.station, ctx.query
  local all = station.import.all
  local imports = {}
  for _, key in ipairs(sortedKeys(station.import.items)) do
    local tile = buildKey("imp", station.id, key)
    if tile and storage.matchesQuery(itemId(key), query) then
      local tooltip = { all and "Ignored while Everything is on" or "Imported into storage" }
      tooltip[#tooltip + 1] = "Shift+click: remove"
      imports[#imports + 1] = { name = itemId(key), key = tile, count = 0, group = IMPORT_GROUP, tooltip = tooltip }
    end
  end
  imports[#imports + 1] = {
    name = ADD_ITEM, key = buildKey("addimp", station.id), count = 0, group = IMPORT_GROUP, label = "+ Import an item",
    tooltip = { "Pick an item to move into storage when it shows up here" },
  }
  imports[#imports + 1] = {
    name = "minecraft:hopper", key = buildKey("all", station.id), count = 0, group = IMPORT_GROUP,
    label = all and "Everything: on" or "Everything: off",
    tooltip = all
        and { "Imports every item, except what is kept or was pushed here", "Filter items stay saved but are ignored", "Click: turn off" }
      or { "Off: only the filter items are imported", "Click: import everything", "Filter items are kept when turned on" },
  }
  return { id = IMPORT_GROUP, title = "Import" }, imports
end

local function actionsSection(ctx)
  local station = ctx.station
  local armed = ctx.st.armed == true
  local actions = {
    {
      name = "minecraft:dropper", key = buildKey("push", station.id), count = 0, group = ACTION_GROUP, label = "Push",
      tooltip = { "Move items from storage into this station", "Pushed items are not imported back" },
    },
  }
  if saved.mode == "ok" and not saved.readOnly then -- rules unknown or a file that cannot be saved: no import
    actions[#actions + 1] = {
      name = "minecraft:hopper_minecart", key = buildKey("now", station.id), count = 0, group = ACTION_GROUP,
      label = "Import now",
      tooltip = { "Run the import rules of this station now", "Kept and pushed items stay" },
    }
  end
  local rest = {
    {
      name = "minecraft:book", key = buildKey("contents", station.id), count = 0, group = ACTION_GROUP, label = "Contents",
      tooltip = { "Look at what is inside this station" },
    },
    {
      name = "minecraft:name_tag", key = buildKey("rename", station.id), count = 0, group = ACTION_GROUP, label = "Rename",
      tooltip = { "Give this station another name" },
    },
    {
      name = "minecraft:tnt", key = buildKey("delete", station.id), count = 0, group = ACTION_GROUP,
      label = armed and "Delete: click again" or "Delete",
      tooltip = armed and { "Click again to delete this station", "Its chest becomes storage again" }
        or { "Its chest becomes storage again" },
    },
  }
  for _, tile in ipairs(rest) do
    if tile.label == "Delete" or tile.label == "Delete: click again" then
      if isMissing(station, ctx.state) then
        actions[#actions + 1] = {
          name = "minecraft:lead", key = buildKey("relink", station.id), count = 0, group = ACTION_GROUP,
          label = "Relink", tooltip = { "Its chest is not on the network", RELINK_HINT, "Name and rules stay" },
        }
      end
    end
    actions[#actions + 1] = tile
  end
  local hidden = hiddenRuleCount(station)
  if hidden > 0 then
    actions[#actions + 1] = {
      name = "minecraft:barrier", key = buildKey("hidden", station.id), count = 0, group = ACTION_GROUP,
      label = "Hidden rules: " .. hidden,
      tooltip = { hidden .. " rule(s) with an item id too long to show a tile", "They still apply; the file holds them" },
    }
  end
  return { id = ACTION_GROUP, title = "Actions" }, actions
end

M.registerSection("keep", keepSection)
M.registerSection("import", importSection)
M.registerSection("actions", actionsSection)

stationClicks.delete = function(player, station, rest, click)
  if rest ~= nil or not click.left then
    return false
  end
  if click.armed then
    return deleteStation(player, station) -- a refusal returns false: the screen refreshes and the label resets
  end
  click.st.armed = true
  return false
end

local function ruleClick(player, station, rest, click, action)
  if rest == nil or not store.isPlainKey(rest) or not click.left then
    return false
  end
  local id = station.id
  if action == "keep" and station.keep[rest] then
    if click.shift then
      local ok, message = store.removeKeep(saved, id, rest)
      if not ok then
        refused(message)
      else
        if runtime.reasons[id] then
          runtime.reasons[id][rest] = nil
        end
        stationRefresh(player)
      end
    else
      openKeepPrompt(player, station, rest)
    end
  elseif action == "imp" and station.import.items[rest] and click.shift then
    local ok, message = store.removeImport(saved, id, rest)
    if not ok then
      refused(message)
    else
      stationRefresh(player)
    end
  end
  return false
end

stationClicks.keep = function(player, station, rest, click)
  return ruleClick(player, station, rest, click, "keep")
end

stationClicks.imp = function(player, station, rest, click)
  return ruleClick(player, station, rest, click, "imp")
end

stationClicks.all = function(player, station, rest, click)
  if rest ~= nil or not click.left then
    return false
  end
  local ok, message = store.setImportAll(saved, station.id, not station.import.all)
  if not ok then
    refused(message)
  else
    stationRefresh(player)
  end
  return false
end

screens.station = {
  render = function(player, query, st)
    local station = stationOf(st.id)
    local state = M.stationState(st.id)
    local problem = problemLine(station) or (isMissing(station, state) and "Missing" or nil)
    local status = station.evacuating and EVACUATING_TEXT or problem
    local head = { id = HEAD_GROUP,
      title = clip(displayName(station) .. (status and (" - " .. status) or "") .. (isMissing(station, state) and ". " .. RELINK_HINT or "")),
      color = problem and not station.evacuating and colors.orange or nil }
    local groups, entries = { head }, {}
    local ctx = { player = player, query = query, station = station, state = state, st = st }
    for _, section in ipairs(sections) do
      local group, tiles = section.build(ctx)
      if group then
        groups[#groups + 1] = group
        for _, entry in ipairs(tiles) do
          entries[#entries + 1] = entry
        end
      end
    end
    return entries, groups
  end,

  click = function(player, key, button, shift, st)
    local action, id, rest = parseKey(key)
    if action == nil or id ~= st.id then
      return
    end
    local station = stationOf(id)
    local click = { armed = st.armed == true, left = button == STACK_BUTTON, shift = shift == true, st = st }
    st.armed = nil
    local handler = stationClicks[action]
    local refreshed = handler and handler(player, station, rest, click)
    if not refreshed and (click.armed or st.armed) then
      api.refreshPlayer(player) -- the Delete tile shows (or loses) its confirmation
    end
  end,

  back = function(player, st)
    M.enter(player, "list")
    api.refreshPlayer(player)
  end,
}

-- Item picker, Push and Contents --------------------------------------------------------------------------
--
-- screen "pick" (st.purpose = "keep" | "import" | "push"): storage's plain items, plus the items that are
-- already a rule of this purpose (shown first, marked, also with nothing in storage). Tile key
-- "@stnpick:<id>:<purpose>:<plainKey>". Keep and Push open an amount box (answers keepadd / pushset), Import
-- adds the filter item at once and stays in the picker so several can be added; Back returns to the station.
-- screen "contents": a snapshot of the station's list() taken when it is opened.
local PICK_TITLE = { keep = "Keep: pick an item", import = "Import: pick an item", push = "Push: pick an item" }
local PICK_VERB = { keep = "kept", import = "imported", push = "pushed" }

local function openPicker(player, station, purpose)
  if not editable() then
    return false
  end
  M.enter(player, "pick", { id = station.id, purpose = purpose })
  api.refreshPlayer(player)
  return true
end

local function backToStation(player, st)
  M.enter(player, "station", { id = st.id })
  api.refreshPlayer(player)
end

stationClicks.now = function(player, station, rest, click)
  if rest ~= nil or not click.left then
    return false
  end
  if saved.mode ~= "ok" or saved.readOnly then
    return false
  end
  local text, reason = M.importNow(station.id)
  if text == nil then
    warn(tostring(reason))
  elseif text == "Imported 0" then
    warn("Nothing to import from " .. displayName(station))
  else
    local moved = string.match(text, "^Imported (%d+)")
    local line = displayName(station) .. ": " .. text
    if moved and tonumber(moved) > 0 and not string.find(text, "storage is full", 1, true) then
      info(line)
    else
      warn(line)
    end
  end
  api.refreshAll()
  return true
end

stationClicks.addkeep = function(player, station, rest, click)
  return rest == nil and click.left and openPicker(player, station, "keep")
end

stationClicks.addimp = function(player, station, rest, click)
  return rest == nil and click.left and openPicker(player, station, "import")
end

stationClicks.push = function(player, station, rest, click)
  return rest == nil and click.left and openPicker(player, station, "push")
end

-- The key and tooltip of the items that are already a rule of this purpose.
local function ruleItems(station, purpose)
  if purpose == "keep" then
    return sortedKeys(station.keep)
  elseif purpose == "import" then
    return sortedKeys(station.import.items)
  end
  return {}
end

local function pickTooltip(station, purpose, key, present)
  if purpose == "keep" then
    return { present and ("Keep " .. station.keep[key] .. " now: click to change") or "Click: keep at least" }
  elseif purpose == "import" then
    return { present and "Already imported" or "Click: import this item" }
  end
  return { "Click: push to " .. displayName(station) }
end

local function isSetupPurpose(purpose)
  return purpose == "setup" or purpose == "relink"
end

screens.pick = {
  render = function(player, query, st)
    if isSetupPurpose(st.purpose) then
      return setupPick.render(player, query, st)
    end
    local station = stationOf(st.id)
    local purpose = st.purpose
    local group = { id = PICK_GROUP, title = displayName(station) .. " - " .. (PICK_TITLE[purpose] or "") }
    local entries, shown = {}, {}
    local room = storage.MAX_RESULTS - 2 -- the Back tile and one spare
    local function add(key, count, present)
      local tile = buildKey("pick", station.id, purpose .. ":" .. key)
      if tile and #entries < room and not shown[key] then
        shown[key] = true
        entries[#entries + 1] = {
          name = itemId(key), key = tile, count = count, group = group.id, tooltip = pickTooltip(station, purpose, key, present),
        }
      end
    end
    local index = api.getIndex()
    for _, key in ipairs(ruleItems(station, purpose)) do
      if storage.matchesQuery(itemId(key), query) then
        add(key, countOf(key), true)
      end
    end
    for _, item in ipairs(storage.search(index, query)) do
      add(storage.plainKey(item.name), item.count, false)
    end
    return entries, { group }
  end,

  click = function(player, key, button, shift, st)
    if isSetupPurpose(st.purpose) then
      return setupPick.click(player, key, button, shift, st)
    end
    local action, id, rest = parseKey(key)
    if action ~= "pick" or id ~= st.id or rest == nil or button ~= STACK_BUTTON then
      return
    end
    local purpose, itemKey = string.match(rest, "^(%l+):(.+)$")
    local station = stationOf(id)
    if purpose ~= st.purpose or station == nil then
      return
    end
    if not store.isPlainKey(itemKey) then
      warn("Only plain items can be " .. PICK_VERB[purpose])
      return
    end
    if not editable() then
      return
    end
    if (purpose == "push" or (purpose == "keep" and station.keep[itemKey] == nil)) and countOf(itemKey) <= 0 then
      warn(pretty(itemKey) .. " is not in storage")
      return
    end
    if purpose == "keep" then
      openAmountPrompt(player, station, "keepadd", itemKey, station.keep[itemKey] or DEFAULT_KEEP, SET_PROMPT)
    elseif purpose == "push" then
      openAmountPrompt(player, station, "pushset", itemKey, DEFAULT_PUSH, PUSH_PROMPT)
    elseif station.import.items[itemKey] ~= nil then
      warn(pretty(itemKey) .. " is already imported")
    else
      local ok, message = store.addImport(saved, id, itemKey)
      if not ok then
        refused(message)
      else
        info("Importing " .. pretty(itemKey) .. " from " .. displayName(station))
        api.refreshAll()
      end
    end
  end,

  back = function(player, st)
    if isSetupPurpose(st.purpose) then
      return setupPick.back(player, st)
    end
    backToStation(player, st)
  end,

  leave = function(player, st)
    if isSetupPurpose(st.purpose) then
      setupPick.leave(player, st)
    end
  end,
}

-- Whether the player's screen is still the one that opened the box: the named screen of this station (and
-- purpose, for the picker). An answer from anywhere else is ignored.
local function screenIs(player, name, id, purpose)
  local st = current[player]
  return st ~= nil and st.name == name and st.id == id and (purpose == nil or st.purpose == purpose)
end

-- The answer of the "add keep" box of the picker: sets the rule (a new one or the amount of an existing one).
M.registerRequest("keepadd", function(player, station, key, amount)
  if not screenIs(player, "pick", station.id, "keep") then
    return
  end
  local ok, message = store.setKeep(saved, station.id, key, amount)
  if not ok then
    refused(message)
    return
  end
  if runtime.reasons[station.id] then
    runtime.reasons[station.id][key] = nil
  end
  local st = current[player]
  if st and st.name == "pick" and st.id == station.id and st.purpose == "keep" then
    M.enter(player, "station", { id = station.id })
  end
  api.refreshAll()
end)

-- The answer of the Push box: moves the items now, reports what really moved, and goes back to the station.
M.registerRequest("pushset", function(player, station, key, amount)
  if not screenIs(player, "pick", station.id, "push") then
    return
  end
  local moved, text = M.pushTo(station.id, key, amount)
  if moved > 0 and (station.import.all or station.import.items[key]) then
    text = text .. ". " .. PUSH_HINT
  end
  local st = current[player]
  if st and st.name == "pick" and st.id == station.id and st.purpose == "push" then
    M.enter(player, "station", { id = station.id })
  end
  api.notify(text, moved > 0 and colors.lightBlue or colors.orange, "Stations")
  api.refreshAll()
end)

-- Contents ---------------------------------------------------------------------------------------------

-- One entry per item kind (id and nbt) of a list() result, biggest first: { name, nbt, key, count }.
local function snapshotOf(list)
  local byKey, kinds = {}, {}
  for _, item in pairs(list) do
    if type(item) == "table" and type(item.name) == "string" and type(item.count) == "number" then
      local nbt = item.nbt ~= "" and item.nbt or nil
      local key = nbt and storage.variantKey(item.name, nbt) or storage.plainKey(item.name)
      local kind = byKey[key]
      if not kind then
        kind = { name = item.name, nbt = nbt, key = key, count = 0 }
        byKey[key] = kind
        kinds[#kinds + 1] = kind
      end
      kind.count = kind.count + item.count
    end
  end
  table.sort(kinds, function(a, b)
    if a.count ~= b.count then
      return a.count > b.count
    end
    if a.name ~= b.name then
      return a.name < b.name
    end
    return a.key < b.key
  end)
  return kinds
end

stationClicks.contents = function(player, station, rest, click)
  if rest ~= nil or not click.left then
    return false
  end
  local list = moves.read(station.peripheral, false)
  M.enter(player, "contents", { id = station.id, missing = list == nil, kinds = list and snapshotOf(list) or {} })
  api.refreshPlayer(player)
  return true
end

screens.contents = {
  render = function(player, query, st)
    local station = stationOf(st.id)
    if st.missing then
      return {}, { { id = CONTENTS_GROUP, title = refText(station) .. " is missing", color = colors.orange } }
    end
    local group = { id = CONTENTS_GROUP, title = displayName(station) .. " - Contents" .. (#st.kinds == 0 and " (empty)" or "") }
    local entries, hidden = {}, 0
    for n, kind in ipairs(st.kinds) do
      local tile = buildKey("item", station.id, tostring(n))
      if #entries >= storage.MAX_RESULTS - 2 and tile and storage.matchesQuery(kind.name, query) then
        hidden = hidden + 1
      elseif tile and storage.matchesQuery(kind.name, query) then
        local entry = { name = kind.name, key = tile, count = kind.count, group = group.id }
        if kind.nbt then
          entry.tooltip = { "A variant of " .. pretty(kind.name) }
        else
          local pushed = math.min(protectedPushed(station, kind.key), kind.count)
          if pushed > 0 then
            entry.tooltip = { pushed .. " pushed (kept from import)" }
          end
        end
        entries[#entries + 1] = entry
      end
    end
    if hidden > 0 then
      entries[#entries + 1] = {
        name = "minecraft:barrier", key = buildKey("more", station.id), count = 0, group = group.id,
        label = hidden .. " more kinds not shown", tooltip = { "Type in the search box to narrow the list" },
      }
    end
    return entries, { group }
  end,

  click = function() end,

  back = backToStation,
}

-- Timer events carry a timer id, not the terminal's name, so they are offered to the registered handlers
-- before the terminal check below. A handler returns true when the timer was its own.
local timers = {}

function M.registerTimer(fn)
  timers[#timers + 1] = fn
end

-- Setting up a station -----------------------------------------------------------------------------------
--
-- Screens: "new" (the detection window), "confirm" (one detected chest, or the Relink question), "pick" with
-- purpose "setup" (several detected, or Pick from list) or "relink", and "name" (naming a new station, or
-- renaming one). All of them are clicks on fixed tiles of the screen the player is on, so a click that
-- arrives after the player left the screen reaches another screen's click handler and does nothing; none of
-- them uses an amount box.
-- One window runs at a time (spec "Setting up a station"): `setup`, owned by one player's screen, with the
-- only extra timer vault has (a one-shot 3 s timer restarted after each poll, gone when the window ends).
-- A window is either "detect" (the drop detection of New station) or "baseline" (only the two baseline
-- polls, so Pick from list and Relink can mark busy inventories; it ends after the second poll).
local YES, CANCEL, SAVE, PICKLIST = "@stnyes", "@stncancel", "@stnsave", "@stnpicklist"
local SETUP_GROUP, INSIDE_GROUP = "stn_setup", "stn_inside"
local SETUP_POLL_SECONDS = 3
local MAX_CANDIDATES = 64 -- inventories a window watches, and tiles a picker shows at once
local MAX_PREVIEW_TILES = 8
local BASELINE_TEXT = "Looking at the network, one moment"
local DROP_TEXT = "Drop an item into the chest now (30 s)"
local NONE_TEXT = "Nothing detected. Use Pick from list"
local NO_INVENTORY_TEXT = "No unused inventory on the network"

local setup -- the running window: { player, st, d, names, lists, skipped, lastChanges, shown, timer, mode }

-- Whether a vault extension (the crafter) that is installed can be busy with changes the index does not
-- know yet. Replaceable by a test.
function M.crafterInstalled()
  local ok, root = pcall(function() return require("vault.extensions").root() end)
  return ok and type(root) == "string" and fs.exists(fs.combine(root, "storage_crafter/vault_extension.lua"))
end

local function endWindow(w)
  if w == nil then
    return
  end
  if w.timer ~= nil then
    pcall(os.cancelTimer, w.timer)
    w.timer = nil
  end
  if setup == w then
    setup = nil
  end
end

-- Drops every player's screen and the setup window (prepare: a restart of the extension starts clean).
function resetScreens()
  endWindow(setup)
  setup = nil
  current = {}
end

-- Every inventory that is not the terminal and not a station (storage chests included), in name order:
-- the names, and how many there are in all (the names are cut to `limit` when one is given).
local function inventoryNames(limit)
  local taken = {}
  for _, station in ipairs(saved.stations) do
    taken[station.peripheral] = true
  end
  local out, total = {}, 0
  local ok, names = pcall(peripheral.getNames)
  if not ok or type(names) ~= "table" then
    return out, 0
  end
  table.sort(names)
  for _, name in ipairs(names) do
    if type(name) == "string" and name ~= api.terminalName and not taken[name] and #name <= store.MAX_PERIPHERAL then
      local typed, isInventory = pcall(peripheral.hasType, name, "inventory")
      if typed and isInventory then
        total = total + 1
        if limit == nil or #out < limit then
          out[#out + 1] = name
        end
      end
    end
  end
  return out, total
end

-- The first inventory of `list` as a tile icon, and its content lines as a tooltip.
local function chestTile(name, list, key, group, busy)
  local tooltip = {}
  if busy then
    tooltip[1] = "Busy: its contents change by themselves"
  end
  for _, line in ipairs(logic.previewLines(list, busy and 6 or 7)) do
    tooltip[#tooltip + 1] = clip(line)
  end
  local first = snapshotOf(list)[1]
  return {
    name = first and first.name or "minecraft:chest", key = key, count = 0, group = group, label = name, tooltip = tooltip,
  }
end

local function toList(player)
  M.enter(player, "list")
  api.refreshPlayer(player)
end

-- Ends a window whose screen cannot go on: the reason is shown on that screen and as a notice.
local function stopWindow(w, text)
  endWindow(w)
  local st = w.st
  if current[w.player] == st then
    st.message = text
    st.window = nil
    warn(text)
    pcall(api.refreshPlayer, w.player)
  end
end

-- One poll of the window (see the spec): read the candidates, tell vault's own changes from a drop, feed
-- the state machine, then act on its answer or start the next timer.
local function pollSetup(w)
  local player, d = w.player, w.d
  if current[player] ~= w.st then
    endWindow(w) -- the player left the screen: nothing to tell
    return
  end
  if not usable() then
    stopWindow(w, "Setup stopped: stations are off until the file is fixed")
    return
  end
  local lists = moves.readMany(w.names)
  local snaps = {}
  for _, name in ipairs(w.names) do
    local list = lists[name]
    if list then
      w.lists[name] = list
      snaps[name] = logic.signature(list)
    end
  end
  for name in pairs(moves.touched()) do
    logic.ignore(d, name) -- vault's own moves are never a drop
  end
  moves.clearTouched()
  local changes = api.changeCount()
  if w.mode == "detect" and d.phase == "detect" then
    local index = api.getIndex()
    local advanced = changes ~= w.lastChanges
    local skipped = false
    for _, name in ipairs(w.names) do
      local chest = index and index.chests[name]
      local now = snaps[name]
      if chest and now ~= nil and not d.busy[name] and not d.ignored[name] and now ~= d.reference[name] then
        if advanced and now == logic.signature(chest.slots) then
          logic.rebase(d, name, now) -- vault changed it (the fresh index shows the same): not a drop
          snaps[name] = now
        elseif api.busy() then
          snaps[name] = d.reference[name] -- an extension is mid-move: the index cannot vouch for it
          skipped = true
        end
      end
    end
    if skipped then
      w.skipped = w.skipped + 1
    end
  end
  w.lastChanges = changes
  local result = logic.feed(d, snaps)
  if w.mode == "baseline" then
    if d.phase ~= "baseline1" and d.phase ~= "baseline2" then
      -- The baseline is done: the picker marks the busy ones now.
      endWindow(w)
      w.st.window = nil
      for name in pairs(d.busy) do
        w.st.busy[name] = true
      end
      api.refreshPlayer(player)
    else
      w.timer = os.startTimer(SETUP_POLL_SECONDS)
    end
    return
  end
  if #result.detected == 1 then
    local name = result.detected[1]
    endWindow(w)
    M.enter(player, "confirm", { mode = "setup", peripheral = name, list = w.lists[name] or {} })
    api.refreshPlayer(player)
  elseif #result.detected > 1 then
    local lists2 = {}
    for _, name in ipairs(result.detected) do
      lists2[name] = w.lists[name] or {}
    end
    endWindow(w)
    M.enter(player, "pick", { purpose = "setup", names = result.detected, lists = lists2, busy = {} })
    api.refreshPlayer(player)
  elseif result.timedOut then
    endWindow(w)
    local text = NONE_TEXT
    if w.skipped > 0 then
      text = (M.crafterInstalled() and "The crafter" or "A vault extension")
        .. " was busy: try again when it is done, or pick the chest from the list"
    end
    w.st.message = text
    w.st.window = nil
    api.refreshPlayer(player)
  else
    w.timer = os.startTimer(SETUP_POLL_SECONDS)
    if w.shown ~= d.phase then
      w.shown = d.phase
      api.refreshPlayer(player)
    end
  end
end

M.registerTimer(function(id)
  local w = setup
  if w == nil or w.timer == nil or id ~= w.timer then
    return false -- not the window's timer (or one of an ended window)
  end
  w.timer = nil
  local ok, err = pcall(pollSetup, w)
  if not ok then
    print("Stations setup failed: " .. firstLine(err))
    stopWindow(w, "Setup failed: " .. firstLine(err))
  end
  return true
end)

-- Starts a window for `names` (at most MAX_CANDIDATES of them) owned by the screen `st`.
local function newWindow(player, st, names, mode)
  moves.clearTouched()
  local watched = {}
  for index = 1, math.min(#names, MAX_CANDIDATES) do
    watched[index] = names[index]
  end
  local d = logic.newDetect(watched)
  local w = {
    player = player, st = st, d = d, names = watched, lists = {}, skipped = 0, lastChanges = api.changeCount(),
    shown = d.phase, mode = mode,
  }
  st.window, st.detect = w, d
  setup = w
  w.timer = os.startTimer(SETUP_POLL_SECONDS)
  return w
end

-- True when a window may start now (one at a time; a window whose player has gone is dropped).
local function windowFree()
  if setup ~= nil then
    if current[setup.player] == setup.st then
      warn("Another station setup is running")
      return false
    end
    endWindow(setup)
  end
  return true
end

function startSetup(player, listState)
  if not editable() then
    return
  end
  if #saved.stations >= store.MAX_STATIONS then
    warn("At most " .. store.MAX_STATIONS .. " stations")
    return
  end
  if not windowFree() then
    return
  end
  api.rescan() -- a fresh index: vault's own earlier changes are in it, so they cannot look like a drop
  local names, total = inventoryNames()
  if #names == 0 then
    warn(NO_INVENTORY_TEXT .. ": connect a chest with a cable first")
    return
  end
  local st = M.enter(player, "new", { total = total })
  newWindow(player, st, names, "detect")
  api.refreshPlayer(player)
end

local function cancelTile()
  return { name = "minecraft:barrier", key = CANCEL, count = 0, label = "Cancel", tooltip = { "Back to the stations" } }
end

screens.new = {
  render = function(player, query, st)
    local d = st.detect
    local text = st.message
    if text == nil then
      text = (d == nil or d.phase == "baseline1" or d.phase == "baseline2") and BASELINE_TEXT or DROP_TEXT
    end
    local group = { id = SETUP_GROUP, title = clip(text), color = st.message and colors.orange or nil }
    local tooltip = { "Choose the chest from all unused inventories", "Shows what is inside each" }
    if (st.total or 0) > MAX_CANDIDATES then
      tooltip[#tooltip + 1] = "Only the first " .. MAX_CANDIDATES .. " of " .. st.total .. " are watched for a drop"
    end
    local pickTile = { name = "minecraft:chest", key = PICKLIST, count = 0, label = "Pick from list", tooltip = tooltip }
    local cancel = cancelTile()
    pickTile.group, cancel.group = group.id, group.id
    return { pickTile, cancel }, { group }
  end,

  click = function(player, key, button, shift, st)
    if button ~= STACK_BUTTON then
      return
    end
    if key == CANCEL then
      toList(player)
    elseif key == PICKLIST then
      local names = inventoryNames()
      if #names == 0 then
        warn(NO_INVENTORY_TEXT)
        return
      end
      local w = st.window
      local pickSt = { purpose = "setup", names = names, lists = {}, busy = {} }
      if st.detect then
        for name in pairs(st.detect.busy) do
          pickSt.busy[name] = true
        end
      end
      if w ~= nil and setup == w and (w.d.phase == "baseline1" or w.d.phase == "baseline2") then
        -- The baseline is still running: the picker takes the window over and waits for its end, so the busy
        -- marks are as good as after the 6 s.
        st.window = nil
        M.enter(player, "pick", pickSt)
        w.st, w.mode, pickSt.window = pickSt, "baseline", w
      else
        M.enter(player, "pick", pickSt)
      end
      api.refreshPlayer(player)
    end
  end,

  leave = function(player, st)
    endWindow(st.window)
  end,
}

screens.confirm = {
  render = function(player, query, st)
    local station = st.mode == "relink" and stationOf(st.id) or nil
    local text = station and ("Relink " .. refText(station) .. " to " .. st.peripheral .. "?")
      or ("Make " .. st.peripheral .. " a station?")
    if station and st.storage then
      text = text .. " Its " .. st.items .. " items go back to storage first"
    end
    local group = { id = SETUP_GROUP, title = clip(text) }
    local tooltip = logic.previewLines(st.list, station and 7 or 8)
    if station then
      table.insert(tooltip, 1, st.storage and "Storage chest: emptied into storage, pushed items forgotten"
        or "Name, rules and pushed items stay")
    end
    local yes = { name = "minecraft:emerald", key = YES, count = 0, group = group.id, label = "Yes", tooltip = tooltip }
    local cancel = cancelTile()
    cancel.group = group.id
    local entries = { yes, cancel }
    local inside = { id = INSIDE_GROUP, title = "Inside" }
    for n, kind in ipairs(snapshotOf(st.list)) do
      if n > MAX_PREVIEW_TILES then
        break
      end
      entries[#entries + 1] = { name = kind.name, key = buildKey("pv", n), count = kind.count, group = inside.id }
    end
    if #entries == 2 then
      inside.title = "Empty"
    end
    return entries, { group, inside }
  end,

  click = function(player, key, button, shift, st)
    if button ~= STACK_BUTTON then
      return
    end
    if key == YES then
      if st.mode == "relink" then
        local station = stationOf(st.id)
        if station then
          relinkNow(player, station, st.peripheral)
        end
      else
        M.enter(player, "name", { mode = "new", peripheral = st.peripheral, list = st.list })
        api.refreshPlayer(player)
      end
    elseif key == CANCEL then
      if st.mode == "relink" and stationOf(st.id) then
        M.enter(player, "station", { id = st.id })
        api.refreshPlayer(player)
      else
        toList(player)
      end
    end
  end,

  back = function(player, st)
    if st.mode == "relink" and stationOf(st.id) then
      M.enter(player, "station", { id = st.id })
      api.refreshPlayer(player)
    else
      toList(player)
    end
  end,
}

-- Why an inventory cannot be a station's new chest, or nil.
local function relinkRefusal(station, name)
  for _, other in ipairs(saved.stations) do
    if other.peripheral == name and other.id ~= station.id then
      return "That chest is already a station"
    end
  end
  return nil
end

local function itemTotal(list)
  local n = 0
  for _, item in pairs(list or {}) do
    n = n + (tonumber(item.count) or 0)
  end
  return n
end

-- Replaces the missing chest of a station (after the player confirmed): rules and pushed amounts stay.
function relinkNow(player, station, name)
  if not editable() then
    return
  end
  local why = relinkRefusal(station, name)
  if why then
    warn(why)
    return
  end
  -- Things may have changed since the question was asked: the old chest must still be missing (a plain
  -- presence check first, the tick's answer may be old), the new one readable.
  local checked, present = pcall(peripheral.isPresent, station.peripheral)
  if checked and present then
    M.enter(player, "station", { id = station.id })
    api.refreshPlayer(player)
    warn(refText(station) .. " is back on the network: nothing to relink")
    return
  end
  if moves.read(name) == nil then
    warn("That chest cannot be read: check its cable")
    return
  end
  -- One save: a chest that is storage is emptied back into storage first, like New station does (the pushed
  -- protection belonged to the old chest and goes); any other inventory is never emptied.
  local index = api.getIndex()
  local wasStorage = index ~= nil and index.chests[name] ~= nil
  local ok, message = store.relink(saved, station.id, name, wasStorage)
  if not ok then
    refused(message)
    return
  end
  -- What the ticks remembered about the old chest, and the back-offs of its notices, do not apply to the new
  -- one: the same reset as a removed station (M.forget). Only pushed protection that could not be saved stays
  -- with a chest that was not storage (the pushed amounts move with the station; from storage they go).
  local id = station.id
  local unsaved = (not wasStorage) and runtime.unsavedPushed[id] or nil
  M.forget(id)
  runtime.unsavedPushed[id] = unsaved
  setExcluded(namesOf(saved))
  M.enter(player, "station", { id = station.id })
  api.afterChange() -- reindexes and refreshes every viewer
  if wasStorage then
    M.evacuate(station.id)
  end
  info(refText(station) .. " is linked to the chosen chest")
end

-- The picker of setup and relink ------------------------------------------------------------------------

function setupPick.render(player, query, st)
  local station = st.id and stationOf(st.id)
  local title = st.message
  if title == nil and st.window then
    title = BASELINE_TEXT
  end
  if title == nil then
    title = st.purpose == "relink" and station and ("Relink " .. displayName(station) .. ": pick its chest") or "Pick the chest"
  end
  local group = { id = SETUP_GROUP, title = clip(title), color = st.message and colors.orange or nil }
  st.shown = {}
  if st.window then
    return {}, { group }
  end
  local needle = string.lower(query or "")
  local matches = {}
  for _, name in ipairs(st.names) do
    if needle == "" or string.find(string.lower(name), needle, 1, true) then
      matches[#matches + 1] = name
    end
  end
  local want = {}
  for index = 1, math.min(#matches, MAX_CANDIDATES) do
    local name = matches[index]
    if st.lists[name] == nil then
      want[#want + 1] = name
    end
  end
  if #want > 0 then
    for name, list in pairs(moves.readMany(want)) do
      st.lists[name] = list -- a list, or false when it cannot be read
    end
  end
  local entries = {}
  for index = 1, math.min(#matches, MAX_CANDIDATES) do
    local name = matches[index]
    local list = st.lists[name]
    local key = list and buildKey("sel", #st.shown + 1)
    if key then
      st.shown[#st.shown + 1] = name
      entries[#entries + 1] = chestTile(name, list, key, group.id, st.busy[name])
    end
  end
  if #matches > MAX_CANDIDATES then
    group.title = clip("Showing " .. MAX_CANDIDATES .. " of " .. #matches .. ": type part of the name in search to narrow")
    entries[#entries + 1] = {
      name = "minecraft:barrier", key = buildKey("more", 1), count = 0, group = group.id,
      label = "Showing " .. MAX_CANDIDATES .. " of " .. #matches,
      tooltip = { "Type part of the name in search to narrow" },
    }
  elseif #matches == 0 then
    group.title = clip("No chest matches \"" .. (query or "") .. "\"")
  end
  return entries, { group }
end

function setupPick.click(player, key, button, shift, st)
  local action, n, rest = parseKey(key)
  if action ~= "sel" or rest ~= nil or button ~= STACK_BUTTON or st.window then
    return
  end
  local name = (st.shown or {})[n]
  local list = name and st.lists[name]
  if not name or not list then
    return
  end
  if st.purpose == "relink" then
    local station = stationOf(st.id)
    if not station then
      return
    end
    local why = relinkRefusal(station, name)
    if why then
      warn(why)
      return
    end
    local index = api.getIndex()
    local storage = index ~= nil and index.chests[name] ~= nil
    M.enter(player, "confirm", {
      mode = "relink", id = station.id, peripheral = name, list = list, storage = storage, items = itemTotal(list),
    })
    api.refreshPlayer(player)
    return
  end
  for _, other in ipairs(saved.stations) do
    if other.peripheral == name then
      warn("That chest is already a station")
      return
    end
  end
  M.enter(player, "name", { mode = "new", peripheral = name, list = list })
  api.refreshPlayer(player)
end

function setupPick.back(player, st)
  if st.purpose == "relink" and st.id and stationOf(st.id) then
    M.enter(player, "station", { id = st.id })
    api.refreshPlayer(player)
  else
    toList(player)
  end
end

function setupPick.leave(player, st)
  endWindow(st.window)
end

stationClicks.relink = function(player, station, rest, click)
  if rest ~= nil or not click.left or not editable() then
    return false
  end
  if not isMissing(station, M.stationState(station.id)) then
    return false -- only while its chest is missing
  end
  local names = inventoryNames()
  if #names == 0 then
    warn(NO_INVENTORY_TEXT)
    return false
  end
  if not windowFree() then
    return false
  end
  local pickSt = M.enter(player, "pick", { id = station.id, purpose = "relink", names = names, lists = {}, busy = {} })
  newWindow(player, pickSt, names, "baseline") -- the busy marks need the two baseline polls
  api.refreshPlayer(player)
  return true
end

stationClicks.rename = function(player, station, rest, click)
  if rest ~= nil or not click.left or not editable() then
    return false
  end
  M.enter(player, "name", { mode = "rename", id = station.id })
  api.refreshPlayer(player)
  return true
end

local function trimmed(text)
  return (string.match(tostring(text or ""), "^%s*(.-)%s*$"))
end

-- "Station N" for the next id, or the next free number when a station already has that name.
local function defaultName()
  local n = saved.nextId
  for _ = 1, store.MAX_STATIONS + 1 do
    local name = "Station " .. n
    if store.validName(saved, name) then
      return name
    end
    n = n + 1
  end
  return "Station " .. n
end

-- Saves a new station for the chosen inventory. A chest that was storage is emptied back into storage.
local function createStation(player, st, name)
  if not editable() then
    return
  end
  for _, other in ipairs(saved.stations) do
    if other.peripheral == st.peripheral then
      warn("That chest is already a station")
      return
    end
  end
  if moves.read(st.peripheral) == nil then
    warn("That chest cannot be read any more: check its cable")
    return
  end
  if name == "" then
    name = defaultName()
  end
  local index = api.getIndex()
  local wasStorage = index ~= nil and index.chests[st.peripheral] ~= nil
  local station, err = store.add(saved, name, st.peripheral)
  if not station then
    refused(err)
    return
  end
  if wasStorage then
    local ok, message = store.setEvacuating(saved, station.id, true)
    if not ok then
      if store.remove(saved, station.id) then
        refused(message)
        return
      end
      -- Neither could be saved: the station exists (and keeps the chest out of storage) with its items inside.
      warn(refText(station) .. " was saved but its old items could not be moved back to storage: delete the station to return the chest")
      wasStorage = false
    end
  end
  setExcluded(namesOf(saved))
  M.enter(player, "station", { id = station.id })
  api.afterChange() -- the chest leaves the index; every viewer's list is refreshed
  if wasStorage then
    M.evacuate(station.id)
  end
  info(refText(station) .. " is set up")
  api.refreshAll()
end

screens.name = {
  render = function(player, query, st)
    local typed = trimmed(st.query)
    local station = st.mode == "rename" and stationOf(st.id) or nil
    local title, tooltip
    if station then
      if typed ~= "" then
        title = "Rename " .. displayName(station) .. " to: " .. typed .. " (from the search box). Press Save"
        tooltip = { clip("New name: " .. typed) }
      else
        title = "Rename " .. displayName(station) .. ": type the new name in the search box, then press Save"
        tooltip = { "Type the new name first" }
      end
    else
      local default = defaultName()
      if typed ~= "" then
        title = "Name: " .. typed .. ", from the search box; clear it for " .. default
        tooltip = { clip("The station will be called " .. typed) }
      else
        title = "Name: " .. default .. " (the search box is empty; type a name to change it)"
        tooltip = { "The station will be called " .. default }
      end
    end
    local group = { id = SETUP_GROUP, title = clip(title) }
    local save = { name = "minecraft:emerald", key = SAVE, count = 0, group = group.id, label = "Save", tooltip = tooltip }
    local cancel = cancelTile()
    cancel.group = group.id
    local entries, groups = { save, cancel }, { group }
    if not station and st.peripheral then
      -- Which chest this is, before anything is created: its network name and what it holds.
      local chest = { id = INSIDE_GROUP, title = "This chest" }
      entries[#entries + 1] = chestTile(st.peripheral, st.list or {}, buildKey("pv", 1), chest.id)
      groups[2] = chest
    end
    return entries, groups
  end,

  click = function(player, key, button, shift, st)
    if button ~= STACK_BUTTON then
      return
    end
    if key == CANCEL then
      if st.mode == "rename" and st.id and stationOf(st.id) then
        M.enter(player, "station", { id = st.id })
        api.refreshPlayer(player)
      else
        toList(player)
      end
    elseif key == SAVE then
      local name = trimmed(st.query)
      if st.mode == "rename" then
        local station = stationOf(st.id)
        if station == nil then
          return
        end
        if name == "" then
          warn("Type the new name in the search box first")
          return
        end
        local ok, message = store.rename(saved, st.id, name)
        if not ok then
          refused(message)
          return
        end
        M.enter(player, "station", { id = st.id })
        api.refreshAll()
      else
        createStation(player, st, name)
      end
    end
  end,

  back = function(player, st)
    if st.mode == "rename" and st.id and stationOf(st.id) then
      M.enter(player, "station", { id = st.id })
      api.refreshPlayer(player)
    else
      toList(player)
    end
  end,
}

-- The hooks ---------------------------------------------------------------------------------------------

-- A screen's answer must be (entries table, non-empty groups array of tables with a string id).
local function validShape(entries, groups)
  if type(entries) ~= "table" or type(groups) ~= "table" or #groups == 0 then
    return false
  end
  for _, group in ipairs(groups) do
    if type(group) ~= "table" or type(group.id) ~= "string" then
      return false
    end
  end
  return true
end

function M.render(player, viewKey, query)
  if viewKey ~= TILE or saved == nil then
    return false
  end
  local st = screenOf(player)
  st.query = query or ""
  local def = screens[st.name]
  local ok, entries, groups = pcall(def.render, player, st.query, st)
  if ok and not validShape(entries, groups) then
    ok, entries = false, "the screen returned no entries or groups"
  end
  if not ok then
    print("Stations screen failed: " .. firstLine(entries))
    warn("That Stations screen failed; back at the list")
    M.enter(player, "list")
    local listOk, listEntries, listGroups = pcall(screens.list.render, player, "", current[player])
    if listOk and validShape(listEntries, listGroups) then
      entries, groups = listEntries, listGroups
    else
      -- Even the list is broken: send a bare grid (the Back tile below) rather than invalid data.
      print("Stations list failed: " .. firstLine(listOk and "the list returned no entries or groups" or listEntries))
      entries, groups = {}, { { id = LIST_GROUP, title = "Stations" } }
    end
  end
  local first = groups[1]
  entries[#entries + 1] = {
    name = "minecraft:arrow", key = BACK, count = 0, label = "Back", group = first.id,
    column = GRID_WIDTH, row = 1,
  }
  -- Last entry in the list is the Back tile, which has a fixed cell; move it first so tiles flow around it.
  table.insert(entries, 1, table.remove(entries))
  local sent, err = safe.send(api, player, entries, groups, "Stations")
  if not sent then
    print("setResults failed: " .. tostring(err))
  end
  return true
end

-- Another extension (or vault) put the player on another view: this one's screen and window end with it.
function M.view(player, oldKey, newKey)
  if oldKey == TILE and newKey ~= TILE and current[player] ~= nil then
    local old = current[player]
    if screens[old.name] and screens[old.name].leave then
      pcall(screens[old.name].leave, player, old)
    end
    current[player] = nil
  end
end

function M.menuClick(player, key, button, shift)
  if type(key) ~= "string" or string.sub(key, 1, 4) ~= "@stn" and key ~= TILE then
    return false
  end
  if saved == nil or api == nil then
    return true
  end
  if key == TILE then
    if button == STACK_BUTTON then
      M.enter(player, "list")
      api.setView(player, TILE)
      if notice and saved.mode ~= "ok" then
        warn(notice)
      end
      api.refreshPlayer(player)
    end
    return true
  end
  if #key > storage.MAX_KEY or current[player] == nil then
    return true -- a click from before the view was applied, or after it closed
  end
  local st, fellBack = screenOf(player)
  if fellBack then
    warn("That station no longer exists")
    api.refreshPlayer(player)
    return true
  end
  if key == BACK then
    if button == STACK_BUTTON then
      local back = screens[st.name].back
      if back then
        back(player, st)
      else
        M.enter(player, "list")
        api.refreshPlayer(player)
      end
    end
    return true
  end
  local ok, err = pcall(screens[st.name].click, player, key, button, shift, st)
  if not ok then
    print("Stations click failed: " .. firstLine(err))
  end
  return true
end

-- The answer of an amount box: "@stn<action>:<id>:<plainKey>" with a whole number from 1 to MAX_AMOUNT.
local function onRequest(player, key, amount)
  local action, id, rest = parseKey(key)
  local handler = action and requests[action]
  if not handler or rest == nil or not store.isPlainKey(rest) or type(player) ~= "string" or current[player] == nil then
    return -- not ours or not a key this module ever sent: ignored
  end
  if type(amount) ~= "number" or amount ~= math.floor(amount) or amount < 1 or amount > store.MAX_AMOUNT then
    warn("Amount must be a whole number from 1 to " .. store.MAX_AMOUNT)
    return
  end
  local station = stationOf(id)
  if station == nil then
    warn("That station no longer exists")
    return
  end
  local ok, err = pcall(handler, player, station, rest, amount)
  if not ok then
    print("Stations request failed: " .. firstLine(err))
  end
end

function M.event(event, a, b, c, d)
  if api == nil then
    return false
  end
  if event == "timer" then
    for _, handler in ipairs(timers) do
      local ok, handled = pcall(handler, a)
      if not ok then
        print("Stations timer failed: " .. firstLine(handled))
      elseif handled then
        return true
      end
    end
    return false
  end
  if a ~= api.terminalName then
    return false
  end
  if event == "terminal_close" or event == "terminal_open" then
    -- A close ends the view; a new open starts at the normal view (main reindexes), so a screen left from
    -- an earlier session (a missed close) must not survive it.
    if type(b) == "string" and current[b] ~= nil then
      leaveView(b)
    end
    return false
  end
  if event == "terminal_request" and type(c) == "string" and string.sub(c, 1, 4) == "@stn" then
    onRequest(b, c, d)
    return true
  end
  return false
end

-- Keep: the answer of the amount box of an existing rule (the picker's add box answers with keepadd).
M.registerRequest("set", function(player, station, key, amount)
  if not screenIs(player, "station", station.id) then
    return
  end
  if saved.mode == "ok" and station.keep[key] == nil then
    warn("The keep rule for " .. pretty(key) .. " was removed: add it again with +")
    return
  end
  local ok, message = store.setKeep(saved, station.id, key, amount)
  if not ok then
    refused(message)
    return
  end
  if runtime.reasons[station.id] then
    runtime.reasons[station.id][key] = nil
  end
  api.refreshAll()
end)


return M
