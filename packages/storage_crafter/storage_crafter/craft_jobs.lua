-- Craft job runner for the storage terminal's turtle crafter (cc_storage_terminal mod).
-- Use it with: local jobs = require("storage_crafter.craft_jobs")
-- It turns a craft plan into turtle batches, moves the items, tracks stock reservations, and runs each
-- job as its own coroutine beside vault. Nothing runs while no job is queued or running.
-- ctx = { getIndex, rescan, terminalName, stations (api.stations, for station deliveries), net, nextId, book, crafters, notify(text, color),
--         progress(text, fraction|nil), afterChange }
-- ctx.afterChange reindexes before it refreshes the viewers, so a rescan right before it would be a second full scan.
-- A job is { player, key, amount, plan, held, deliver, onSuccess, quiet, onDone, produced }; plan comes from storage_crafter.craft_planner.
-- job.held is what the job still reserves (key -> count): the planner's stock reservation, lowered as
-- the job moves those items into the turtle and raised by crafted intermediates later steps need.
-- job.produced counts what the plan's last step made of job.key; runner.jobs holds the running jobs.
-- The queue limit (MAX_QUEUE) counts queued jobs, not running ones.
-- A terminate leaves whatever is in the turtle there; the next job's emptyTurtle recovers it.
-- Jobs interleave at their yields, so each batch reads ctx.getIndex() fresh; a short push triggers one
-- ctx.rescan() and a retry (low compute: no rescan per batch).
local crafterLib = require("storage_crafter.crafter")
local protocol = require("storage_crafter.crafter_protocol")
local recipes = require("storage_crafter.recipes")
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.MAX_QUEUE = 16
M.MAX_BATCH = 64
M.OUTPUT_ROOM_SLOTS = 6 -- a batch's output may fill this many turtle slots
M.WAKE_EVENT = "storage_craft_wake"
M.IDLE_EVENT = "storage_craft_idle"
M.FIRST_OUTPUT_SLOT = 10

function M.new(ctx)
  return { ctx = ctx, queue = {}, jobs = {}, reservations = {}, running = {}, active = 0, wasBusy = false }
end

function M.reserved(runner, key)
  return runner.reservations[key] or 0
end

-- Returns fn(key) -> stock minus every queued or running job's reservation, never below 0.
function M.freeStock(runner, index)
  return function(key)
    return math.max(0, storage.count(index, key) - M.reserved(runner, key))
  end
end

function M.idle(runner)
  return #runner.queue == 0 and runner.active == 0
end

-- True while crafting is paused (ctx.paused, optional): queued jobs wait, a running job finishes.
local function paused(runner)
  local fn = runner.ctx.paused
  if fn == nil then return false end
  local ok, answer = pcall(fn)
  return ok and answer == true
end

-- Work that must finish before vault may stop or restart: a running job, or a queued one that is allowed to
-- run (a paused queue only waits; it is dropped by a stop, like any queue that is not saved).
function M.working(runner)
  return runner.active > 0 or (#runner.queue > 0 and not paused(runner))
end

-- Changes what `job` holds of `key` by `delta` (never below 0) and the runner's total with it.
local function hold(runner, job, key, delta)
  local have = job.held[key] or 0
  local now = math.max(0, have + delta)
  job.held[key] = now > 0 and now or nil
  local total = (runner.reservations[key] or 0) + (now - have)
  runner.reservations[key] = total > 0 and total or nil
end

-- deliver = true (a craft queued for a take that found too little stock) hands the result to the
-- terminal's output slots at the end; deliver = { station = id } pushes it into that vault station
-- instead (ctx.stations().pushTo); otherwise (an order) the result stays in storage.
-- onSuccess (optional) runs when the job succeeded; its text result is added to the success notice.
-- options (optional): quiet = true sends no notice for the job's success or failure (a stock keeper's restock);
-- onDone(success, message) runs once after the job ended and released its reservations (inside pcall),
-- also when the queue is failed for "No crafter online". It is not called when the program is terminated.
-- A plan step marked `provisional` has a record made from a recipe viewer layout (craft_layout): its first
-- batch is one craft, and that craft's reply fills in the output's stack size and the byproducts.
function M.submit(runner, player, key, amount, plan, deliver, onSuccess, options)
  if #runner.queue >= M.MAX_QUEUE then return false, "Crafter queue full" end
  local job = { player = player, key = key, amount = amount, plan = plan, held = {}, deliver = (type(deliver) == "table" and type(deliver.station) == "number") and { station = deliver.station } or deliver == true,
    onSuccess = onSuccess,
    quiet = options ~= nil and options.quiet == true, onDone = options and options.onDone, produced = 0 }
  for reserveKey, count in pairs(plan.reserve or {}) do
    hold(runner, job, reserveKey, count)
  end
  runner.queue[#runner.queue + 1] = job
  os.queueEvent(M.WAKE_EVENT)
  return true
end

-- A bare item id (all variants, as a player's order names it) and its plain key (id@, as a stock restock
-- names it) are the same item here; a variant key stays itself.
local function sameItem(key)
  local id, variant = storage.parseKey(key)
  if variant == nil then return storage.plainKey(id) end
  return key
end

-- What is still to be made of `key`, whoever queued it: the queued jobs' amounts plus the running jobs'
-- amounts not yet produced. What a job produced is back in storage and counted there (crafter.fromTurtle).
function M.pending(runner, key)
  local want = sameItem(key)
  local total = 0
  for _, job in ipairs(runner.queue) do
    if sameItem(job.key) == want then total = total + job.amount end
  end
  for job in pairs(runner.jobs) do
    if sameItem(job.key) == want then total = total + math.max(0, job.amount - (job.produced or 0)) end
  end
  return total
end

-- Tells the job's onDone hook how it ended; a throwing hook must not break the runner.
local function finish(job, success, message)
  if job.onDone then pcall(job.onDone, success, message) end
end

-- Gives back everything the job still holds.
local function release(runner, job)
  for key, count in pairs(job.held or {}) do
    hold(runner, job, key, -count)
  end
end

-- The item id of a key, e.g. "minecraft:oak_log"; never the raw "id@" key.
local function itemName(key)
  return (storage.parseKey(key))
end

local shortName = storage.prettyName -- "Oak Planks", the name players read

-- Crafts per batch: limited by the crafts left, the protocol maximum, the smallest ingredient stack,
-- and the turtle's free slots for the output; one at a time when the recipe has byproducts.
local function batchSize(index, step, left)
  local record = step.record
  if step.provisional then return 1 end
  if record.byproducts and next(record.byproducts) ~= nil then return 1 end
  local b = math.min(left, M.MAX_BATCH)
  local ingredients = {}
  for ingredient in pairs(recipes.ingredients(record)) do ingredients[#ingredients + 1] = ingredient end
  storage.prefetchStackSizes(index, ingredients)
  for _, ingredient in ipairs(ingredients) do
    b = math.min(b, storage.stackSize(index, ingredient))
  end
  local output = record.output
  b = math.min(b, math.max(1, math.floor(M.OUTPUT_ROOM_SLOTS * output.maxCount / output.count)))
  return math.max(1, b)
end

-- Loads one batch into the crafting cells, all cells in parallel. A cell that came up short rescans once
-- and its rest is loaded again (those cells in parallel too). `consumed(key, n)` is told what left
-- storage. Returns true, or false, message (naming the first short cell's item).
local function load(ctx, index, crafter, record, b, consumed)
  local loads = {}
  for cell = 1, 9 do
    local key = record.grid[cell]
    if key then loads[#loads + 1] = { key = key, amount = b, slot = recipes.cellSlot(cell) } end
  end
  local moved, loadError = crafterLib.toTurtleMany(index, loads, crafter.name)
  local retry, retryAt = {}, {}
  for position, load in ipairs(loads) do
    consumed(load.key, moved[position])
    if loadError then
      -- A push raised: record what the others moved (the cleanup empties the turtle), then raise it.
      crafter.slots[load.slot] = crafter.slots[load.slot] or { name = itemName(load.key), count = math.max(1, moved[position]) }
    elseif moved[position] < b then
      retry[#retry + 1] = { key = load.key, amount = b - moved[position], slot = load.slot }
      retryAt[#retry] = position
    end
  end
  if loadError then error(loadError, 0) end
  if #retry > 0 then
    index = ctx.rescan()
    local more, retryError = crafterLib.toTurtleMany(index, retry, crafter.name)
    for n, load in ipairs(retry) do
      consumed(load.key, more[n])
      moved[retryAt[n]] = moved[retryAt[n]] + more[n]
    end
    if retryError then
      for position, load in ipairs(loads) do
        crafter.slots[load.slot] = crafter.slots[load.slot] or { name = itemName(load.key), count = math.max(1, moved[position]) }
      end
      error(retryError, 0)
    end
  end
  -- Remember the slots so a failure empties them even though the turtle never reported them.
  local short
  for position, load in ipairs(loads) do
    crafter.slots[load.slot] = crafter.slots[load.slot] or { name = itemName(load.key), count = math.max(1, moved[position]) }
    if moved[position] < b and not short then short = load.key end
  end
  if short then return false, "Not enough " .. itemName(short) end
  return true
end

-- Moves every slot of the last reply back into storage, all slots in parallel. Returns true, or false, message.
local function returnSlots(index, crafter)
  local list = crafterLib.slotList(crafter.slots)
  local moved, pullError = crafterLib.fromTurtleMany(index, crafter.name, list)
  local stuck = false
  for position, entry in ipairs(list) do
    if moved[position] >= entry.count then
      crafter.slots[entry.slot] = nil
    else
      stuck = true
    end
  end
  if pullError then error(pullError, 0) end
  if stuck then return false, "Storage full" end
  return true
end

-- What the steps after `i` still take of `key` from storage.
local function laterDemand(steps, i, key)
  local total = 0
  for j = i + 1, #steps do
    total = total + (recipes.ingredients(steps[j].record)[key] or 0) * steps[j].crafts
  end
  return total
end

-- Step `i` made `produced` of its key and they are back in storage: hold as many as later steps need.
-- The last step of a delivering job holds the product (up to job.amount) until the delivery take is done.
local function holdProduced(runner, job, i, produced)
  local key = job.plan.steps[i].key
  if i == #job.plan.steps and key == job.key then job.produced = (job.produced or 0) + produced end
  local need = laterDemand(job.plan.steps, i, key)
  if job.deliver and i == #job.plan.steps and key == job.key then need = need + job.amount end
  local want = math.min((job.held[key] or 0) + produced, need)
  local extra = want - (job.held[key] or 0)
  if extra > 0 then hold(runner, job, key, extra) end
end

-- Runs the plan, then hands the product to the terminal. Returns true, text or false, message.
local function execute(runner, crafter, job)
  local ctx = runner.ctx
  local index
  local steps = job.plan.steps
  local total = #steps
  local label = "Crafting " .. job.amount .. " " .. shortName(job.key)
  local function consumed(key, n)
    if n > 0 then hold(runner, job, key, -n) end
  end

  for i, step in ipairs(steps) do
    local left = step.crafts
    while left > 0 do
      index = ctx.getIndex()
      local b = batchSize(index, step, left)
      if next(crafter.slots) ~= nil then
        local ok, err = crafterLib.emptyTurtle(index, crafter, ctx.net, ctx.nextId)
        if not ok then return false, err end
      end
      local loaded, loadErr = load(ctx, index, crafter, step.record, b, consumed)
      if not loaded then return false, loadErr end

      local reply = crafterLib.request(crafter, ctx.net, ctx.nextId, { type = "craft", times = b })
      if reply == nil then return false, "Crafter " .. crafter.name .. " offline" end
      if reply.ok == false then return false, tostring(reply.err or "craft failed") end
      if reply.crafted ~= b then return false, "Crafted " .. tostring(reply.crafted) .. " of " .. b end

      if step.provisional then
        -- The first craft of a recipe made from a layout: learn what the layout could not say.
        local maxCount, slots = reply.outputMaxCount, reply.slots
        if type(maxCount) == "number" and maxCount == math.floor(maxCount) and maxCount >= 1 and maxCount <= 64 then
          step.record.output.maxCount = maxCount
        end
        if protocol.isSlots(slots or {}) then step.record.byproducts = recipes.byproductsOf(slots or {}) end
        step.provisional = nil
      end

      local returned, returnErr = returnSlots(index, crafter)
      if not returned then return false, returnErr end
      left = left - b
      holdProduced(runner, job, i, b * step.record.output.count)
      ctx.progress(label .. ": step " .. i .. "/" .. total, (i - 1) / total)
    end
  end

  local name = shortName(job.key)
  if not job.deliver then
    return true, "Crafted " .. job.amount .. " " .. name
  end
  index = ctx.rescan()
  -- Take no more than the stock minus what other jobs hold; this job's own hold is not "other".
  local others = math.max(0, M.reserved(runner, job.key) - (job.held[job.key] or 0))
  local allowed = math.min(job.amount, math.max(0, storage.count(index, job.key) - others))
  local moved, reason = 0, nil
  local stationId = type(job.deliver) == "table" and job.deliver.station or nil
  if stationId then
    -- Release this job's own hold first: pushTo takes only unreserved stock.
    hold(runner, job, job.key, -(job.held[job.key] or 0))
    local stations = ctx.stations()
    local station = stations.find(stationId)
    local stationName = station and station.name or ("station " .. stationId)
    local code
    if stations.importsKey(stationId, job.key) then
      -- Imports were switched on while the turtle crafted: the import tick would pull the push back.
      reason = "That station imports this item"
    elseif allowed > 0 then
      moved, reason, code = stations.pushTo(stationId, job.key, allowed)
      if code == "capacity" then reason = "station full" end
    end
    moved = moved or 0
    local text = "Crafted " .. job.amount .. " " .. name .. ", " .. moved .. " sent to " .. stationName
    if allowed > moved then
      text = text .. ", " .. (allowed - moved) .. " in storage (" .. tostring(reason or "unknown") .. ")"
    end
    if allowed < job.amount then
      text = text .. ", " .. (job.amount - allowed) .. " not delivered (not found in storage)"
    end
    return true, text
  end
  if allowed > 0 then
    moved, reason = storage.take(index, job.key, allowed, ctx.terminalName, M.FIRST_OUTPUT_SLOT)
  end
  hold(runner, job, job.key, -(job.held[job.key] or 0))
  if allowed < job.amount and moved >= allowed then reason = "stock" end
  if moved >= job.amount then
    return true, "Crafted " .. job.amount .. " " .. name
  end
  local missing = job.amount - moved
  if reason == "stock" then
    return true, "Crafted " .. job.amount .. " " .. name .. ", " .. missing .. " not delivered (not found in storage)"
  end
  return true, "Crafted " .. job.amount .. " " .. name .. ", " .. missing .. " in storage (output full)"
end

-- Runs one job on `crafter` to the end. Returns true, message or false, message. Always releases the
-- reservations and the crafter. A "Terminated" error is cleaned up after, then raised again.
function M.runJob(runner, crafter, job)
  local ctx = runner.ctx
  job.held = job.held or {}
  runner.jobs[job] = true
  runner.active = runner.active + 1
  crafter.busy = true
  local ok, success, message = pcall(execute, runner, crafter, job)
  local terminated = not ok and success == "Terminated"
  if not ok then success, message = false, crafterLib.describeError(crafter, success) end

  if not success and not terminated then
    -- Best effort: put whatever is in the turtle back into storage.
    pcall(crafterLib.emptyTurtle, ctx.getIndex(), crafter, ctx.net, ctx.nextId)
  end

  -- Clean up before anything a callback could throw.
  release(runner, job)
  runner.jobs[job] = nil
  crafter.busy = false
  runner.active = runner.active - 1
  if terminated then error("Terminated", 0) end

  if success and job.onSuccess then
    local ranHook, extra = pcall(job.onSuccess)
    if ranHook and type(extra) == "string" then message = message .. ", " .. extra end
  end
  if not job.quiet then
    if success then
      pcall(ctx.notify, message)
    else
      pcall(ctx.notify, "Craft failed: " .. message, (_G.colors or {}).orange)
    end
  end
  finish(job, success, message)
  -- afterChange reindexes before it refreshes the viewers: no rescan of its own right before it.
  pcall(ctx.afterChange)
  return success, message
end

-- A job coroutine that died with anything but "Terminated" is reported, not swallowed.
local function reportDeath(runner, ok, err)
  if not ok and err ~= "Terminated" then
    pcall(runner.ctx.notify, "Craft job error: " .. tostring(err), (_G.colors or {}).orange)
  end
end

local function freeCrafter(ctx)
  for _, crafter in ipairs(ctx.crafters) do
    if crafter.online and not crafter.busy then return crafter end
  end
  return nil
end

local function anyUsable(ctx)
  for _, crafter in ipairs(ctx.crafters) do
    if crafter.online then return true end
  end
  return false
end

local function prune(runner)
  local alive = {}
  for _, entry in ipairs(runner.running) do
    if coroutine.status(entry.co) ~= "dead" then alive[#alive + 1] = entry end
  end
  runner.running = alive
end

-- Hands one event to every job coroutine that waits for it (or has no filter), the way parallel.lua
-- does; "terminate" always goes through. Finished coroutines are dropped.
local function deliver(runner, event)
  for _, entry in ipairs(runner.running) do
    if entry.filter == nil or entry.filter == event[1] or event[1] == "terminate" then
      local ok, filter = coroutine.resume(entry.co, unpack(event, 1, event.n))
      reportDeath(runner, ok, filter)
      entry.filter = ok and filter or nil
    end
  end
  prune(runner)
end

local function start(runner, crafter, job)
  crafter.busy = true
  local entry = { co = coroutine.create(function() M.runJob(runner, crafter, job) end) }
  runner.running[#runner.running + 1] = entry
  local ok, filter = coroutine.resume(entry.co)
  reportDeath(runner, ok, filter)
  entry.filter = ok and filter or nil
  prune(runner)
end

-- Waits for storage_craft_wake and starts each queued job on a free online crafter in its own coroutine
-- (none while ctx.paused() is true: queued jobs wait, and are not failed for a missing crafter, until a wake
-- event arrives after the pause ended).
-- Resumes those coroutines with every event. Raises "Terminated" on a terminate event.
function M.loop(runner)
  local ctx = runner.ctx
  while true do
    while #runner.queue > 0 and not paused(runner) do
      local crafter = freeCrafter(ctx)
      if not crafter then break end
      runner.wasBusy = true
      start(runner, crafter, table.remove(runner.queue, 1))
    end
    if #runner.queue > 0 and #runner.running == 0 and not anyUsable(ctx) and not paused(runner) then
      -- Nothing could ever run these jobs: fail them instead of holding their stock.
      for _, job in ipairs(runner.queue) do
        release(runner, job)
        if not job.quiet then pcall(ctx.notify, "Craft failed: No crafter online", (_G.colors or {}).orange) end
        finish(job, false, "No crafter online")
      end
      runner.queue = {}
      ctx.afterChange()
    end
    if runner.wasBusy and not M.working(runner) then -- also when only a paused queue is left
      runner.wasBusy = false
      os.queueEvent(M.IDLE_EVENT)
    end
    local event = table.pack(os.pullEventRaw())
    deliver(runner, event)
    if event[1] == "terminate" then error("Terminated", 0) end
  end
end

return M
