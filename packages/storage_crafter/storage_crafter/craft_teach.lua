-- Recipe teaching for the storage crafter (cc_storage_terminal mod): one player lays a recipe out in
-- the terminal's deposit slots, the turtle tries it, and a working recipe is saved in the book.
-- Use it with: local teach = require("storage_crafter.craft_teach")
-- State is { teacher, foreignDeposit, leftAt, timeout }. Deposit slots are only ever pulled from,
-- through a storage chest (crafter.bridgeDeposit); nothing is pushed into them.
-- ctx is { getIndex, rescan, terminalName, net, nextId, book, crafters, notify, progress, afterChange }.
-- ctx.afterChange reindexes before it refreshes the viewers, so a caller never needs rescan() right before it.
local crafter = require("storage_crafter.crafter")
local protocol = require("storage_crafter.crafter_protocol")
local recipes = require("storage_crafter.recipes")
local storage = require("cc_storage_terminal.storage_index")

local M = {}

local OUTPUT_SLOT = 16

function M.new(timeoutSeconds)
  return { teacher = nil, foreignDeposit = false, leftAt = nil, timeout = timeoutSeconds }
end

-- Returns true, or false and the reason when someone else is teaching.
function M.enter(teach, player)
  if teach.teacher ~= nil and teach.teacher ~= player then
    return false, teach.teacher .. " is teaching a recipe"
  end
  teach.teacher = player
  teach.leftAt = nil
  return true
end

-- A deposit by anyone but the teacher returns the notice to show and blocks the next Learn.
function M.onDeposit(teach, player)
  if teach.teacher == nil or teach.teacher == player then return nil end
  teach.foreignDeposit = true
  return player .. ": deposits are paused while " .. teach.teacher .. " teaches"
end

function M.onClose(teach, player, now)
  if teach.teacher ~= nil and teach.teacher == player then teach.leftAt = now end
end

function M.onOpen(teach, player)
  if teach.teacher ~= nil and teach.teacher == player then teach.leftAt = nil end
end

function M.expired(teach, now)
  return teach.leftAt ~= nil and now - teach.leftAt >= teach.timeout
end

-- "minecraft:wooden_pickaxe" -> "wooden pickaxe"
local short = storage.prettyName -- "Oak Planks", the name players read

local function gridKey(item)
  if item.nbt == nil or item.nbt == "" then return storage.plainKey(item.name) end
  return storage.variantKey(item.name, item.nbt)
end

-- Builds the record from the laid-out grid (inspect slots) and the craft reply, or nil.
local function buildRecord(laid, reply, player)
  local out = reply.slots and reply.slots[OUTPUT_SLOT]
  if not out then return nil end
  local grid = {}
  for cell = 1, 9 do
    local item = laid[recipes.cellSlot(cell)]
    if item then grid[cell] = gridKey(item) end
  end
  return {
    output = {
      key = storage.variantKey(out.name, out.nbt), name = out.name, nbt = out.nbt,
      count = out.count, maxCount = reply.outputMaxCount,
    },
    grid = grid, byproducts = recipes.byproductsOf(reply.slots),
    taughtBy = player, taughtAt = os.epoch("utc"),
  }
end

-- Notes what now sits in a turtle cell: cleanup works from crafter.slots, so this holds even if no
-- request answers later.
local function noteLoaded(turtle, cell, n, item)
  turtle.slots = turtle.slots or {}
  turtle.slots[recipes.cellSlot(cell)] = { name = item and item.name or "unknown", nbt = item and item.nbt, count = n }
end

-- Moves deposit slots 1..9 into the turtle's cells, one item each. Returns moved, then the failure
-- reason from crafter.bridgeDeposit ("storage" or "turtle"; "pull" when a listed cell's pull moved nothing) when a cell with an item could not be laid out.
-- With the terminal's list() (no server tick) only the occupied cells are touched and they run side by
-- side through crafter.bridgeDepositMany; without it every cell is tried in turn.
local function loadGrid(index, ctx, turtle)
  local listed = storage.terminalList(ctx.terminalName)
  local moved, failure = 0, nil
  if listed then
    local cells = {}
    for slot = 1, 9 do
      local item = listed[slot]
      if item and (tonumber(item.count) or 0) > 0 then cells[#cells + 1] = { slot = slot, cell = slot } end
    end
    if #cells == 0 then return 0 end
    local results, bridgeError = crafter.bridgeDepositMany(index, ctx.terminalName, turtle.name, cells)
    for position, entry in ipairs(cells) do
      local n, why = results[position][1], results[position][2]
      -- The list showed this cell occupied but nothing moved (a refused or failed pull): not an empty cell.
      if n == 0 and why == nil then why = "pull" end
      if n > 0 then noteLoaded(turtle, entry.cell, n, listed[entry.slot]) end
      moved = moved + n
      failure = failure or why
    end
    if bridgeError then error(bridgeError, 0) end
    return moved, failure
  end
  for slot = 1, 9 do
    local n, why = crafter.bridgeDeposit(index, ctx.terminalName, slot, turtle.name, slot)
    if why then return moved, why end
    if n > 0 then noteLoaded(turtle, slot, n) end
    moved = moved + n
  end
  return moved
end

local function tryRecipe(ctx, turtle, player)
  local index = ctx.getIndex()
  local moved, why = loadGrid(index, ctx, turtle)
  if why == "storage" then return false, "Storage full" end
  if why == "pull" then return false, "An item could not be moved out of the deposit slots" end
  if why then return false, "The crafter did not take an item of the recipe" end
  if moved == 0 then return false, "Lay out the recipe in the deposit slots" end
  local laid, err = crafter.request(turtle, ctx.net, ctx.nextId, { type = "inspect" })
  if not laid then return false, "Crafter not answering: " .. tostring(err) end
  local reply, craftErr = crafter.request(turtle, ctx.net, ctx.nextId, { type = "craft", times = 1 })
  if not reply then return false, "Crafter not answering: " .. tostring(craftErr) end
  if not reply.ok then return false, "Not a recipe" end
  -- Replies come over the network: only well-formed slot tables may reach buildRecord.
  if not protocol.isSlots(laid.slots or {}) or not protocol.isSlots(reply.slots or {}) then
    return false, "Not a recipe: the crafter sent unreadable slots"
  end
  local record = buildRecord(laid.slots or {}, reply, player)
  if not record then return false, "Not a recipe" end
  local valid, why = recipes.validRecord(record.output.key, record)
  if not valid then return false, "Not a recipe: " .. tostring(why) end
  local saved, saveErr = recipes.store(ctx.book, record)
  if not saved then return false, saveErr end
  return true, "Learned " .. record.output.count .. " " .. short(record.output.name)
end

-- Reindexes and refreshes the viewers once. ctx.afterChange does both (it reindexes first); a ctx
-- without one only rescans.
local function refresh(ctx)
  if ctx.afterChange then ctx.afterChange() else ctx.rescan() end
end

-- Tries the laid-out grid on `turtle`. Returns ok, message. The turtle is emptied afterwards either way,
-- even when trying raises; that error (a "Terminated" too) is raised again once the cleanup is done,
-- except a detached turtle, which gives the message "Crafter <name> gone".
function M.learn(teach, ctx, turtle, player)
  if teach.foreignDeposit then
    teach.foreignDeposit = false
    return false, "Someone else used the deposit slots: check the grid, then Learn again"
  end
  local ranEmpty, emptied, emptyErr = pcall(crafter.emptyTurtle, ctx.getIndex(), turtle, ctx.net, ctx.nextId)
  if not ranEmpty then return false, crafter.describeError(turtle, emptied) end
  if not emptied then return false, emptyErr end
  local ran, ok, message = pcall(tryRecipe, ctx, turtle, player)
  local failure
  if not ran then failure, ok, message = ok, false, nil end
  local ranClean, cleaned, cleanErr = pcall(crafter.emptyTurtle, ctx.getIndex(), turtle, ctx.net, ctx.nextId)
  if not ranClean then cleaned, cleanErr = false, crafter.describeError(turtle, cleaned) end
  -- One reindex, after the turtle is empty: a saved recipe also refreshes the viewers (afterChange reindexes
  -- first), anything else only rescans.
  local refreshed, refreshError = pcall(function()
    if ok then refresh(ctx) else ctx.rescan() end
  end)
  if not refreshed and failure == nil then
    failure = refreshError
    if ok and tostring(refreshError) ~= "Terminated" then
      failure = "the recipe was saved, but refreshing failed: " .. tostring(refreshError)
    end
  end
  if failure ~= nil then
    if crafter.isGoneError(failure, turtle) then return false, crafter.describeError(turtle, failure) end
    error(failure, 0)
  end
  if not cleaned then
    if ok then
      return false, message .. ", but the turtle could not be emptied: " .. tostring(cleanErr)
    end
    return false, message .. " (the turtle could not be emptied: " .. tostring(cleanErr) .. ")"
  end
  return ok, message
end

-- Ends teaching and pulls whatever is left in the deposit slots into storage. Returns the item count moved.
function M.done(teach, ctx)
  teach.teacher, teach.foreignDeposit, teach.leftAt = nil, false, nil
  local moved = storage.deposit(ctx.getIndex(), ctx.terminalName)
  refresh(ctx)
  return moved
end

function M.forget(ctx, outputKey)
  local record = recipes.get(ctx.book, outputKey)
  if not record then return false, "No such recipe" end
  recipes.remove(ctx.book, outputKey)
  local saved, err = recipes.save(ctx.book)
  if not saved then
    recipes.put(ctx.book, record)
    return false, err
  end
  if ctx.afterChange then ctx.afterChange() end
  return true, "Forgot " .. short(record.output.name)
end

return M
