-- ranch.depot: everything the turtle does at the dock with its inventory: staging fuel, feed and single
-- Empty Buckets before a pass, checking the fixed receivers, and delivering cargo one slot at a time.
-- Each world call that changes the inventory is one dock action: journaled before the call, settled from the
-- live slot deltas after it (also when the call reported failure or the program was terminated in it), and
-- cleared in one write. Nothing here digs, searches, retries or moves anywhere but the dock's own turns.
--
-- Entry points (Ctx = { cfg, species, fixture, route, journal, nav, deps }; Result = ranch Result):
--   preflight(ctx, need) -> Result      stage supplies and check capacity at the verified dock
--   checkCollector(ctx) -> Result       observe the one configured passive path (never takes from it)
--   deliver(ctx) -> Result, integer     one eligible slot per call; the units that really left
--   recover(ctx) -> Result              settle the outstanding dock action by deltas, then face home
--   clearInputHold(ctx) -> Result       explicit Recover: the held slots were emptied
--   supplySlot(scan, itemId, exactCount?) -> integer | nil
--   readScan(ctx) -> Scan | nil, Result    the inventory after the drain barrier (Scan.empty = proven empty slots)
--   plainScan(scan) -> Scan                what a journaled baseline holds (size, free, slots)
--   slotDeltas(before, after) -> { gain, loss } | nil   per-slot changes between a saved and a live scan (nil: unreadable)
--   (the last three are for ranch.breed's feed intent, which judges its call by the same slot deltas)
-- Need = { farthestPost, feedCount, milkJobs, woolJobs, cargo = Stack[] } (all counts whole, 0 or more; Stack is
-- the one of turtle_lib.inventory.fits): the farthest post of the coming pass, the feed items it uses, the
-- Empty Buckets / shearings it plans, and the next bounded harvest.
--
-- Result codes (kind): preflight and friends -- ok; wait: need_fuel, need_items (detail.itemId, amount),
--   inventory_full, delivery_full, collector_full, need_peripheral (detail.side bottom/back/right,
--   itemId the qualified block); blocked: wrong_fuel, no_fuel_gain, refuel_failed, mixed_feed_input,
--   split_failed, input_hold (detail.slots), input_hold_remains, unexpected_receipt (detail.slots, the slots now
--   held), inventory_changed, inventory_unreadable, action_pending, action_foreign, plus nav's dock codes
--   (unknown_pose, pending_recovery, not_at_dock, wrong_facing, marker_changed, held, ...); error: save_failed,
--   bad_ctx, bad_need, bad_fuel.
-- Reading: shears are worn when their durability left (maxDamage - damage) is below the shearings planned, or not
-- shown at all; the answer is `need_items` (itemId = shears, amount = what is left). Slot 16 is the fuel slot,
-- never space for anything else. A passive collector is checked with one unit of the species' first product.
local util = require("turtle_lib.util")
local inventory = require("turtle_lib.inventory")
local stream = require("turtle_lib.state_stream")
local pose = require("turtle_lib.pose")
local route = require("ranch.route")
local journal = require("ranch.journal")
local config = require("ranch.config")

local copy, isInt = util.copy, util.isInt
local ask = journal.ask
local TERMINATED = stream.TERMINATED

local M = {}

M.FUEL_SLOT = journal.FUEL_SLOT
M.FUEL_IDS = { ["minecraft:coal"] = true, ["minecraft:charcoal"] = true }
M.FUEL_EXPECTED = "minecraft:coal"
M.MAX_BURNS = 64
M.MAX_RECEIVER_SLOTS = 256
M.MAX_JOBS = 16
M.MAX_FEED = journal.MAX_FEED
-- stack sizes that differ from 64 where no live slot shows one
M.STACK_LIMITS = { ["minecraft:bucket"] = 16, ["minecraft:egg"] = 16, ["minecraft:milk_bucket"] = 1,
  ["minecraft:shears"] = 1, ["minecraft:water_bucket"] = 1 }

local FUEL_SLOT = M.FUEL_SLOT
-- where each role sits, as the turtle's peripheral side at the facing it is used from, and the side named in
-- a Result (dock frame: the feed chest is behind, the collector to the right)
local ROLE = {
  delivery = { facing = 0, peripheral = "bottom", side = "bottom" },
  feed = { facing = 2, peripheral = "front", side = "back" },
  collector = { facing = 0, peripheral = "right", side = "right" },
}

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

local function saveFailed(j)
  return result("error", "save_failed", { why = j.faultWhy })
end

local function ok(code, detail) return result("ok", code, detail) end

-------------------------------------------------------------------------------------------- shapes

-- The parts of a Ctx, or nil, a bad_ctx Result. Everything is read inside a protected call: a context
-- that throws when read is no context.
local function open(ctx)
  local called, c = pcall(function()
    if type(ctx) ~= "table" then return nil end
    local cfg, sp, fixture, rt, j, nv, deps = ctx.cfg, ctx.species, ctx.fixture, ctx.route, ctx.journal, ctx.nav, ctx.deps
    if type(cfg) ~= "table" or type(sp) ~= "table" or type(fixture) ~= "table" or type(rt) ~= "table"
      or type(j) ~= "table" or type(j.snap) ~= "table" or type(nv) ~= "table" or type(deps) ~= "table"
      or type(deps.turtle) ~= "table" or type(deps.peripheral) ~= "table" then
      return nil
    end
    if not isInt(cfg.fuelMargin) or type(cfg.feedInput) ~= "boolean" or type(cfg.collector) ~= "string"
      or type(sp.feedId) ~= "string" or type(sp.cargoIds) ~= "table" or type(fixture.endpoints) ~= "table" then
      return nil
    end
    local cargo = {}
    for _, id in ipairs(sp.cargoIds) do
      if type(id) ~= "string" then return nil end
      cargo[id] = true
    end
    return { cfg = cfg, sp = sp, fixture = fixture, route = rt, j = j, nav = nv, deps = deps, turtle = deps.turtle,
      cargo = cargo, cargoList = sp.cargoIds, between = ctx.between }
  end)
  if not called then
    if c == TERMINATED then error(c, 0) end
    c = nil
  end
  if not c then return nil, result("error", "bad_ctx") end
  return c
end

local function validStack(st)
  return type(st) == "table" and type(st.name) == "string" and st.name ~= "" and isInt(st.count) and st.count >= 0
    and st.count <= journal.MAX_COUNT and isInt(st.stackLimit) and st.stackLimit >= 1 and st.stackLimit <= journal.MAX_COUNT
    and type(st.identityKnown) == "boolean" and (st.nbt == nil or type(st.nbt) == "string")
end

-- A plain, checked copy of a Need, or nil.
local function readNeed(c, raw)
  return ask(function()
    if type(raw) ~= "table" then return nil end
    local need = { farthestPost = raw.farthestPost, feedCount = raw.feedCount, milkJobs = raw.milkJobs, woolJobs = raw.woolJobs,
      cargo = {} }
    if not isInt(need.farthestPost) or need.farthestPost < 0 or need.farthestPost > c.cfg.stations then return nil end
    if not isInt(need.feedCount) or need.feedCount < 0 or need.feedCount > M.MAX_FEED then return nil end
    for _, key in ipairs({ "milkJobs", "woolJobs" }) do
      if not isInt(need[key]) or need[key] < 0 or need[key] > M.MAX_JOBS then return nil end
    end
    if type(raw.cargo) ~= "table" or #raw.cargo > 32 then return nil end
    for i = 1, #raw.cargo do
      local st = raw.cargo[i]
      if not validStack(st) then return nil end
      need.cargo[i] = { name = st.name, nbt = st.nbt, count = st.count, stackLimit = st.stackLimit, identityKnown = st.identityKnown }
    end
    return need
  end)
end

-------------------------------------------------------------------------------------- the turtle

local function drain(c)
  local called, err = pcall(c.j.drain, c.j)
  if not called and err == TERMINATED then error(err, 0) end
  return called
end

-- A plain scan (size, free, slots) from turtle_lib.inventory.scan: only slots whose item reads completely
-- are kept, so a slot that is absent is empty or unreadable (see emptySlots), never half known.
local function sanitizeScan(scan)
  if type(scan) ~= "table" or not isInt(scan.size) or scan.size < 1 or scan.size > journal.MAX_SLOTS
    or not isInt(scan.free) or scan.free < 0 or scan.free > scan.size or type(scan.slots) ~= "table" then
    return nil
  end
  local out = { size = scan.size, free = scan.free, slots = {} }
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if type(item) == "table" and config.validId(item.name) and isInt(item.count) and item.count >= 1
      and item.count <= journal.MAX_COUNT and (item.nbt == nil or (type(item.nbt) == "string" and #item.nbt <= 200)) then
      local clean = { name = item.name, count = item.count, nbt = item.nbt }
      if isInt(item.maxCount) and item.maxCount >= 1 and item.maxCount <= journal.MAX_COUNT then clean.maxCount = item.maxCount end
      if isInt(item.space) and item.space >= 0 and item.space <= journal.MAX_COUNT then clean.space = item.space end
      -- durability evidence, only as a whole pair that makes sense (the product settlement reads tool wear from it)
      if isInt(item.damage) and item.damage >= 0 and item.damage <= journal.MAX_DURABILITY
        and isInt(item.maxDamage) and item.maxDamage >= item.damage and item.maxDamage <= journal.MAX_DURABILITY then
        clean.damage, clean.maxDamage = item.damage, item.maxDamage
      end
      out.slots[slot] = clean
    end
  end
  return out
end

-- The slots proven empty: every slot without a readable item counts as empty only when the scan's own count of
-- empty slots says there is no unreadable one.
local function emptySlots(scan)
  local empty, n = {}, 0
  for slot = 1, scan.size do
    if scan.slots[slot] == nil then
      n = n + 1
      empty[slot] = true
    end
  end
  if n == scan.free then return empty end
  return {}
end

-- The inventory now (after the drain barrier), with `empty` = the proven empty slots; nil when unreadable.
local function readScan(c)
  if not drain(c) then return nil end
  local scan = ask(function() return sanitizeScan(inventory.scan(c.turtle)) end)
  if not scan then return nil end
  scan.empty = emptySlots(scan)
  -- every slot is an item or proven empty: nothing is done over a slot that cannot be read
  for slot = 1, scan.size do
    if scan.slots[slot] == nil and not scan.empty[slot] then return nil end
  end
  return scan
end

-- What the snapshot saves: size, free and the readable slots.
local function plain(scan)
  return { size = scan.size, free = scan.free, slots = copy(scan.slots) }
end

local function unreadable()
  return result("blocked", "inventory_unreadable")
end

local function holdSet(c)
  local set, hold = {}, c.j.snap.inputHold
  if type(hold) == "table" then
    for _, slot in ipairs(hold.slots) do set[slot] = true end
  end
  return set
end

local function limitOf(scan, id)
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and item.name == id and item.maxCount then return item.maxCount end
  end
  return M.STACK_LIMITS[id] or 64
end

-- Capacity of the turtle for inventory.fits: never the fuel slot or a held slot, an occupied slot only when
-- its remaining space is known.
local function turtleSlots(scan, hold)
  local out = {}
  for slot = 1, scan.size do
    if slot ~= FUEL_SLOT and not hold[slot] then
      local item = scan.slots[slot]
      if item == nil then
        if scan.empty[slot] then out[slot] = { space = 64, identityKnown = true } end
      else
        local space = item.space or (item.maxCount and item.maxCount - item.count)
        if space and space >= 0 then out[slot] = { name = item.name, nbt = item.nbt, space = space, identityKnown = true } end
      end
    end
  end
  return out
end

-- The species' cargo aboard (outside the fuel slot and the held slots) as stacks for fits.
local function heldCargo(c, scan, hold)
  local out = {}
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and slot ~= FUEL_SLOT and not hold[slot] and c.cargo[item.name] then
      out[#out + 1] = { name = item.name, nbt = item.nbt, count = item.count, stackLimit = item.maxCount or limitOf(scan, item.name),
        identityKnown = item.maxCount ~= nil }
    end
  end
  return out
end

local function countOf(scan, hold, id)
  local n = 0
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and slot ~= FUEL_SLOT and not hold[slot] and item.name == id and item.nbt == nil then n = n + item.count end
  end
  return n
end

local function selection(c)
  local slot = ask(c.turtle.getSelectedSlot)
  return isInt(slot) and slot or nil
end

local function reselect(c, slot)
  if slot then ask(c.turtle.select, slot) end
end

-- The fixed receiver or source of `role`, seen from the settled dock pose: the fixture proves the block, then
-- the inventory is read through the peripheral. nil, a wait Result when either is missing.
local function missing(c, role)
  local id = c.fixture.endpoints[role]
  return result("wait", "need_peripheral", { side = ROLE[role].side, itemId = type(id) == "string" and id or nil })
end

-- Read with the pose the journal holds; the endpoint answers for that pose only.
local function readInventory(c, peripheralSide)
  local per = c.deps.peripheral
  return ask(function()
    local inv = per.wrap(peripheralSide)
    if type(inv) ~= "table" then return nil end
    local size = inv.size()
    if not isInt(size) or size < 1 or size > M.MAX_RECEIVER_SLOTS then return nil end
    local list = inv.list()
    if type(list) ~= "table" then return nil end
    local slots, items = {}, {}
    for slot = 1, size do
      local entry, limit = list[slot], inv.getItemLimit(slot)
      local limitOk = isInt(limit) and limit >= 1
      if entry == nil then
        if limitOk then slots[slot] = { space = limit, identityKnown = true } end
      else
        local name, count = entry.name, entry.count
        if type(name) ~= "string" or not isInt(count) or count < 1 then return nil end
        local detail = inv.getItemDetail(slot)
        local known, nbt = false, nil
        if type(detail) == "table" and detail.name == name and detail.count == count and isInt(detail.maxCount)
          and detail.maxCount >= 1 and (detail.nbt == nil or type(detail.nbt) == "string") then
          known, nbt = true, detail.nbt
          local cap = math.min(limitOk and limit or 0, detail.maxCount)
          if limitOk and count <= cap then
            slots[slot] = { name = name, nbt = nbt, space = cap - count, identityKnown = true }
          end
        end
        items[#items + 1] = { slot = slot, name = name, count = count, nbt = nbt, known = known }
      end
    end
    return { slots = slots, items = items }
  end)
end

local function receiver(c, role)
  local info = ROLE[role]
  local pose = copy(c.j.snap.pose)
  if ask(c.fixture.verifyEndpoint, role, pose, c.turtle, c.deps.peripheral) ~= true then return nil, missing(c, role) end
  local inv = readInventory(c, info.peripheral)
  if not inv then return nil, missing(c, role) end
  return inv
end

----------------------------------------------------------------------------------------- journal use

-- Units of an item (identity) in a read receiver. An entry whose details could not be read has no known identity
-- and counts for nothing: it can never confirm a receipt.
local function held(inv, id, nbt)
  local n = 0
  for _, item in ipairs(inv.items) do
    if item.known and item.name == id and item.nbt == nbt then n = n + item.count end
  end
  return n
end

-- Whether the receiver lists an entry of this item that could not be read: its identity is unknown, so the count
-- before a drop is not a baseline and a later read could not tell stock from receipt.
local function unreadableOf(inv, id)
  for _, item in ipairs(inv.items) do
    if item.name == id and not item.known then return true end
  end
  return false
end

-- nil when the receiver now holds the `sent` units of the journaled delivery on top of what it held before, else
-- the `delivery_unconfirmed` Result (receiver gone or unreadable, no journaled count, or the units are not there).
local function receiptFault(c, action, sent)
  local after = receiver(c, "delivery")
  if not after or type(action.receiverBefore) ~= "number" or held(after, action.id, action.nbt) < action.receiverBefore + sent then
    return result("blocked", "delivery_unconfirmed", { itemId = action.id, amount = sent })
  end
end


-- nil, or the Result of a refused or failed write.
local function commit(c, patch)
  local r = c.j:commit(patch)
  if r.kind == "ok" then return nil end
  if r.code == "save_failed" then return r end
  return result("blocked", "intent_refused", r.detail)
end

local function gate(c, ignoreHold)
  if c.j:latched() then return saveFailed(c.j) end
  local snap = c.j.snap
  if snap.action ~= nil then return result("blocked", "action_pending", { station = 0 }) end
  if not ignoreHold and snap.inputHold ~= nil then
    return result("blocked", "input_hold", { slots = copy(snap.inputHold.slots) })
  end
end

local function union(a, b)
  local set, out = {}, {}
  for _, list in ipairs({ a or {}, b or {} }) do
    for _, slot in ipairs(list) do
      if not set[slot] then
        set[slot] = true
        out[#out + 1] = slot
      end
    end
  end
  table.sort(out)
  return out
end

local function sameIdentity(a, b)
  return a.name == b.name and a.nbt == b.nbt
end

-- What an action did, from its saved scan and the one now. A slot that is neither proven empty nor readable
-- in either scan cannot be judged: `unreadable`. Per slot: `gain` is what arrived (identity and amount),
-- `loss` what left of the old stack.
local function deltas(action, after)
  local before = action.before
  if before.size ~= after.size then return nil end
  local beforeEmpty, out = emptySlots(before), { gain = {}, loss = {} }
  for slot = 1, before.size do
    local b, a = before.slots[slot], after.slots[slot]
    if a == nil and not after.empty[slot] then return nil end
    if (b ~= nil or beforeEmpty[slot]) then
      if b and a and sameIdentity(a, b) then
        if a.count > b.count then out.gain[slot] = { name = a.name, nbt = a.nbt, count = a.count - b.count }
        elseif a.count < b.count then out.loss[slot] = { name = b.name, nbt = b.nbt, count = b.count - a.count } end
      else
        if b then out.loss[slot] = { name = b.name, nbt = b.nbt, count = b.count } end
        if a then out.gain[slot] = { name = a.name, nbt = a.nbt, count = a.count } end
      end
    end
  end
  return out
end

local function sorted(set)
  local out = {}
  for slot in pairs(set) do out[#out + 1] = slot end
  table.sort(out)
  return out
end

-- Judges the deltas of one action: { hold = slots with something unexpected, lost = items left that no call of
-- this action explains, plus the numbers the operation reports }.
local function judge(c, action, after)
  local d = deltas(action, after)
  if not d then return nil end
  local hold, lost, out = {}, false, {}
  local op = action.op
  local function matches(item) return item.name == action.id and item.nbt == action.nbt end
  local explained = {}
  if op == "deliver" then
    local loss = d.loss[action.slot]
    out.sent = 0
    if loss and matches(loss) then
      out.sent = loss.count
      explained[action.slot] = "loss"
    end
  elseif op == "refuel" then
    local loss = d.loss[FUEL_SLOT]
    out.consumed = 0
    if loss and matches(loss) then
      out.consumed = loss.count
      explained[FUEL_SLOT] = "loss"
    end
  elseif op == "feed_top_up" then
    out.gained = 0
    local over = {}
    for slot, gain in pairs(d.gain) do
      if slot ~= FUEL_SLOT and matches(gain) then
        out.gained = out.gained + gain.count
        over[slot] = true
      end
    end
    if out.gained <= action.limit then
      for slot in pairs(over) do explained[slot] = "gain" end
    end
  else
    local from, to = d.loss[action.slot], d.gain[action.targetSlot]
    out.done = false
    if from and to and matches(from) and matches(to) and from.count == action.limit and to.count == action.limit then
      out.done = true
      explained[action.slot], explained[action.targetSlot] = "loss", "gain"
    end
  end
  -- anything that arrived and no call of this action explains is held; anything that left unexplained is lost
  for slot in pairs(d.gain) do
    if explained[slot] ~= "gain" then hold[slot] = true end
  end
  for slot in pairs(d.loss) do
    if explained[slot] ~= "loss" then lost = true end
  end
  out.hold, out.lost = sorted(hold), lost
  return out
end

-- Clears the action (and adds the held slots) in one write, then answers for the operation. `mode` is "recover"
-- when the action was left by an earlier run: a call that never happened or moved less is then a settled
-- state, not a failed attempt. Returns Result, units.
local function settle(c, mode)
  local action = copy(c.j.snap.action)
  -- a delivery the receiver did not corroborate stays latched until a local operator clears it
  if action.unconfirmed then return result("blocked", "delivery_unconfirmed", { itemId = action.id }), 0 end
  local after = readScan(c)
  if not after then return unreadable(), 0 end
  local fuel = action.op == "refuel" and ask(c.turtle.getFuelLevel) or nil
  local verdict = judge(c, action, after)
  if not verdict then return unreadable(), 0 end
  local patch = { action = journal.CLEAR }
  if #verdict.hold > 0 then
    local existing = c.j.snap.inputHold and c.j.snap.inputHold.slots
    patch.inputHold = { slots = union(existing, verdict.hold) }
  end
  local op = action.op
  local units = verdict.sent or verdict.gained or verdict.consumed or 0
  -- the receipt is judged before the intent is cleared: what the receiver does not show is saved as an unconfirmed
  -- intent in one write, so an interruption anywhere in here settles again to the same verdict
  if op == "deliver" and (verdict.sent or 0) > 0 and #verdict.hold == 0 and not verdict.lost then
    local bad = receiptFault(c, action, verdict.sent)
    if bad then
      local latched = copy(action)
      latched.unconfirmed = true
      local failedLatch = commit(c, { action = latched })
      if failedLatch then return failedLatch, units end
      return bad, units
    end
  end
  local failed = commit(c, patch)
  if failed then return failed, units end
  local recovering = mode == "recover"
  if #verdict.hold > 0 then
    return result("blocked", "unexpected_receipt", { slots = verdict.hold, itemId = action.id }), units
  end
  if verdict.lost then return result("blocked", "inventory_changed", { itemId = action.id }), units end
  if op == "deliver" then
    local rest = action.limit - verdict.sent
    if recovering then return ok("settled", { amount = verdict.sent, itemId = action.id }), units end
    if rest > 0 then return result("wait", "delivery_full", { amount = rest, itemId = action.id }), units end
    return ok(nil, { amount = verdict.sent, itemId = action.id }), units
  elseif op == "feed_top_up" then
    if recovering then return ok("settled", { amount = verdict.gained, itemId = action.id }), units end
    if verdict.gained == 0 then return result("wait", "need_items", { itemId = action.id, amount = action.limit }), units end
    return ok(nil, { amount = verdict.gained, itemId = action.id }), units
  elseif op == "refuel" then
    local gain = (isInt(fuel) and isInt(action.fuelBefore)) and fuel - action.fuelBefore or nil
    if verdict.consumed == 0 then
      if recovering then return ok("settled", { amount = 0 }), 0 end
      return result("blocked", "refuel_failed", { itemId = action.id }), 0
    end
    if verdict.consumed > action.limit then return result("blocked", "inventory_changed", { itemId = action.id }), units end
    if gain == nil then return result("blocked", "bad_fuel"), units end
    if gain <= 0 then return result("blocked", "no_fuel_gain", { itemId = action.id, amount = 0 }), units end
    return ok(recovering and "settled" or nil, { amount = gain, itemId = action.id }), units
  end
  if verdict.done then return ok(recovering and "settled" or nil, { itemId = action.id }), 1 end
  if recovering then return ok("settled", { amount = 0 }), 0 end
  return result("blocked", "split_failed", { itemId = action.id }), 0
end

-- Journals `action`, runs `calls` (turtle commands only) and settles. Only the program's termination escapes:
-- any other error from the calls leaves the deltas to say what happened.
local function transact(c, action, calls)
  -- a slot that was not read before cannot be judged after: nothing is changed over it
  local unread = 0
  for slot = 1, action.before.size do
    if action.before.slots[slot] == nil then unread = unread + 1 end
  end
  if unread ~= action.before.free then return unreadable(), 0 end
  local failed = commit(c, { action = action })
  if failed then return failed, 0 end
  local called, err = pcall(calls)
  if not called and err == TERMINATED then error(err, 0) end
  return settle(c, "live")
end

-- The last look before a transfer, one query and nothing else between it and the call: the slot still holds
-- exactly the journaled item (`want` = { name, count, nbt? }; nil = the slot must still be empty). The plain query
-- reports name and count only, so the detailed one is used: it alone carries nbt, and an item of the same name and
-- count with other components must not be moved. Whether that query itself yields in real CC is the window
-- nothing can close; the settlement then reads every slot delta and a receipt it cannot confirm is never ok.
local function slotIs(c, slot, want)
  local now = c.turtle.getItemDetail(slot, true)
  if want == nil then return now == nil end
  return type(now) == "table" and now.name == want.name and now.count == want.count and now.nbt == want.nbt
end

----------------------------------------------------------------------------------------------- turns

-- ctx.between (optional, additive): asked between the settled commands of one staging run; a truthy answer stops it with the
-- wait result "interrupted" (a Pause or a close at the next safe boundary), never in the middle of a command.
local function interrupted(c)
  if type(c.between) == "function" and c.between() then return result("wait", "interrupted") end
end


-- The dock's own turns, one journaled step at a time through nav (allowed turns come from the config).
local function turnTo(c, facing)
  local snap = c.j.snap
  if not snap.known then return result("blocked", "unknown_pose") end
  if snap.pending then return result("blocked", "pending_recovery") end
  local gate0 = c.nav:verifyDock(snap.pose.f)
  if gate0.kind ~= "ok" then return gate0 end
  local steps = route.leg(c.route, 0, snap.pose.f, 0, facing)
  if not steps then return result("error", "bad_turn") end
  -- the short way may be a turn this configuration never makes (a left turn from facing 1 with only a feed
  -- chest): then the way is right turns only, each of which nav checks again
  local function allowed()
    for _, step in ipairs(steps) do
      if not c.nav.turns[step.post .. ":" .. step.op .. ":" .. step.from.f] then return false end
    end
    return true
  end
  if not allowed() then
    steps = {}
    local at = copy(snap.pose)
    for _ = 1, (facing - at.f) % 4 do
      local to = pose.nextPose(at, "turnRight")
      steps[#steps + 1] = { op = "turnRight", from = at, to = to, post = 0 }
      at = to
    end
  end
  for i, step in ipairs(steps) do
    -- a Pause stops a multi-turn trip at the next settled turn
    local stop = i > 1 and interrupted(c)
    if stop then return stop end
    local r = c.nav:step(step, false, c.cfg.fuelMargin)
    if r.kind ~= "ok" then return r end
  end
  return ok()
end

-- Back to the canonical facing, when the dock is settled and nothing is outstanding.
local function faceHome(c)
  local snap = c.j.snap
  if snap.known and snap.pending == nil and snap.action == nil and snap.post == 0 and snap.pose.f ~= 0 then
    -- a turn that failed on the way out is still held by nav: the way home is made of other steps
    local held = c.nav:held()
    if held and held.post == 0 then c.nav:releaseHold() end
    return turnTo(c, 0)
  end
  return ok()
end

-- A refused operation goes home first; a save failure on that way is the news, not the refusal.
local function homeOr(c, refusal)
  local back = faceHome(c)
  if back.kind == "ok" then return refusal end
  local detail = {}
  for k, v in pairs(type(back.detail) == "table" and back.detail or {}) do detail[k] = v end
  detail.refused = refusal.code
  detail.refusedDetail = refusal.detail
  return result(back.kind, back.code, detail)
end

----------------------------------------------------------------------------------------- operations

local function burn(c, scan, fuel)
  local item = scan.slots[FUEL_SLOT]
  local action = { kind = "dock", station = 0, op = "refuel", slot = FUEL_SLOT, id = item.name, nbt = item.nbt, limit = 1,
    before = plain(scan), fuelBefore = fuel }
  -- the last guard: the dock marker right after a drain, then the journaled intent and the call
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked end
  return (transact(c, action, function()
    c.turtle.select(FUEL_SLOT)
    c.turtle.refuel(1)
  end))
end

local function ensureFuel(c, need)
  if need.farthestPost == 0 then return nil end
  local floor = route.fuelFloor(need.farthestPost, c.cfg.fuelMargin)
  for _ = 1, M.MAX_BURNS + 1 do
    local stop = interrupted(c)
    if stop then return stop end
    -- every burn stands on its own proof of the dock
    local docked = c.nav:verifyDock()
    if docked.kind ~= "ok" then return docked end
    local scan = readScan(c)
    if not scan then return unreadable() end
    local fuel = ask(c.turtle.getFuelLevel)
    if fuel == "unlimited" then return nil end
    if not isInt(fuel) then return result("error", "bad_fuel") end
    if fuel >= floor then return nil end
    local item = scan.slots[FUEL_SLOT]
    if item == nil then
      if not scan.empty[FUEL_SLOT] then return unreadable() end
      return result("wait", "need_fuel", { amount = floor - fuel, itemId = M.FUEL_EXPECTED })
    end
    if not M.FUEL_IDS[item.name] then
      return result("blocked", "wrong_fuel", { itemId = item.name, expectedId = M.FUEL_EXPECTED })
    end
    local r = burn(c, scan, fuel)
    if r.kind ~= "ok" then return r end
  end
  return result("wait", "need_fuel", { itemId = M.FUEL_EXPECTED })
end

-- A slot to receive `id` items: a compatible partial stack first, else the lowest proven-empty slot.
local function destination(scan, hold, id, amount)
  local partial
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and slot ~= FUEL_SLOT and not hold[slot] and item.name == id and item.nbt == nil then
      local space = item.space or (item.maxCount and item.maxCount - item.count)
      if space and space >= amount then return slot end
      if space and space > 0 and not partial then partial = slot end
    end
  end
  if partial then return partial end
  for slot = 1, scan.size do
    if slot ~= FUEL_SLOT and not hold[slot] and scan.empty[slot] then return slot end
  end
end

-- At the feed chest (facing 2): the destination is chosen from a fresh scan, then the queue is drained, the dock
-- and the chest (the whole chest) are verified, and the last thing before the one bounded suck is a
-- non-yielding look at the destination slot. Every slot delta is judged afterwards.
local function suckFeed(c, missingCount)
  local feedId = c.sp.feedId
  local scan = readScan(c)
  if not scan then return unreadable() end
  local hold = holdSet(c)
  local slot = destination(scan, hold, feedId, missingCount)
  local stack = { name = feedId, count = missingCount, stackLimit = limitOf(scan, feedId), identityKnown = true }
  if not slot or not inventory.fits({ stack }, turtleSlots(scan, hold)) then
    return result("wait", "inventory_full", { itemId = feedId })
  end
  local g = c.nav:verifyDock(2)
  if g.kind ~= "ok" then return g end
  local chest, absent = receiver(c, "feed")
  if not chest then return absent end
  local available = 0
  for _, item in ipairs(chest.items) do
    if item.name ~= feedId or item.nbt ~= nil or not item.known then
      return result("blocked", "mixed_feed_input", { itemId = item.name, expectedId = feedId })
    end
    available = available + item.count
  end
  if available == 0 then return result("wait", "need_items", { itemId = feedId, amount = missingCount }) end
  local amount = math.min(missingCount, available)
  -- the scan and the chest read took time: a Pause queued meanwhile stops before the intent and the suck
  local stop = interrupted(c)
  if stop then return stop end
  local was = scan.slots[slot]
  local action = { kind = "dock", station = 0, op = "feed_top_up", slot = slot, id = feedId, limit = amount, before = plain(scan) }
  return (transact(c, action, function()
    c.turtle.select(slot)
    -- the last look: no yielding call between it and the suck
    if slotIs(c, slot, was) then c.turtle.suck(amount) end
  end))
end

local function topUp(c, missingCount)
  local scan = readScan(c)
  if not scan then return unreadable() end
  local hold = holdSet(c)
  local stack = { name = c.sp.feedId, count = missingCount, stackLimit = limitOf(scan, c.sp.feedId), identityKnown = true }
  if not inventory.fits({ stack }, turtleSlots(scan, hold)) then
    return result("wait", "inventory_full", { itemId = c.sp.feedId })
  end
  local turned = turnTo(c, 2)
  -- a Pause leaves the turtle where the last settled turn put it: the way back is made when it resumes
  if turned.code == "interrupted" then return turned end
  if turned.kind ~= "ok" then return homeOr(c, turned) end
  local stop = interrupted(c)
  if stop then return stop end
  local r = suckFeed(c, missingCount)
  local back = faceHome(c)
  if back.kind ~= "ok" then return back end
  return r
end

local function ensureFeed(c, need)
  if need.feedCount == 0 then return nil end
  local scan = readScan(c)
  if not scan then return unreadable() end
  local have = countOf(scan, holdSet(c), c.sp.feedId)
  if have >= need.feedCount then return nil end
  local short = need.feedCount - have
  if not c.cfg.feedInput then return result("wait", "need_items", { itemId = c.sp.feedId, amount = short }) end
  local r = topUp(c, short)
  if r.kind ~= "ok" then return r end
  scan = readScan(c)
  if not scan then return unreadable() end
  have = countOf(scan, holdSet(c), c.sp.feedId)
  if have < need.feedCount then return result("wait", "need_items", { itemId = c.sp.feedId, amount = need.feedCount - have }) end
end

local function ensureShears(c, need)
  local id = c.sp.supplyId
  if need.woolJobs == 0 or c.cfg.shear ~= "native" or type(id) ~= "string" then return nil end
  local scan = readScan(c)
  if not scan then return unreadable() end
  local hold, best = holdSet(c), 0
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and slot ~= FUEL_SLOT and not hold[slot] and item.name == id then
      local left = ask(function()
        local detail = c.turtle.getItemDetail(slot)
        local full = c.turtle.getItemDetail(slot, true)
        for _, d in ipairs({ full, detail }) do
          if type(d) == "table" and isInt(d.damage) and isInt(d.maxDamage) and d.maxDamage > 0 then
            return d.maxDamage - d.damage
          end
        end
      end)
      if isInt(left) and left > best then best = left end
    end
  end
  if best < need.woolJobs then return result("wait", "need_items", { itemId = id, amount = best }) end
end

-- One single Empty Bucket per planned milk action, each in a slot of its own.
local function ensureBuckets(c, need)
  local id = c.sp.supplyId
  if need.milkJobs == 0 or id ~= "minecraft:bucket" then return nil end
  for _ = 1, M.MAX_JOBS + 1 do
    local stop = interrupted(c)
    if stop then return stop end
    local scan = readScan(c)
    if not scan then return unreadable() end
    local hold = holdSet(c)
    local singles, total, source = 0, 0, nil
    for slot = 1, scan.size do
      local item = scan.slots[slot]
      if item and slot ~= FUEL_SLOT and not hold[slot] and item.name == id and item.nbt == nil then
        total = total + item.count
        if item.count == 1 then singles = singles + 1 elseif not source then source = slot end
      end
    end
    if total < need.milkJobs then return result("wait", "need_items", { itemId = id, amount = need.milkJobs - total }) end
    if singles >= need.milkJobs then return nil end
    if not source then return result("blocked", "inventory_changed", { itemId = id }) end
    local target
    for slot = 1, scan.size do
      if slot ~= FUEL_SLOT and slot ~= source and not hold[slot] and scan.empty[slot] then
        target = slot
        break
      end
    end
    if not target then return result("wait", "inventory_full", { itemId = id }) end
    local g = c.nav:verifyDock()
    if g.kind ~= "ok" then return g end
    local action = { kind = "dock", station = 0, op = "split_bucket", slot = source, targetSlot = target, id = id, limit = 1,
      before = plain(scan) }
    local r = transact(c, action, function()
      c.turtle.select(source)
      c.turtle.transferTo(target, 1)
    end)
    if r.kind ~= "ok" then return r end
  end
  return result("blocked", "split_failed", { itemId = id })
end

local function ensureCapacity(c, need)
  local active = need.milkJobs + need.woolJobs > 0 or #need.cargo > 0
  if not active then return nil end
  local scan = readScan(c)
  if not scan then return unreadable() end
  local hold = holdSet(c)
  if #need.cargo > 0 and not inventory.fits(need.cargo, turtleSlots(scan, hold)) then
    return result("wait", "inventory_full")
  end
  local g = c.nav:verifyDock()
  if g.kind ~= "ok" then return g end
  local inv, absent = receiver(c, "delivery")
  if not inv then return absent end
  local stacks = heldCargo(c, scan, hold)
  for _, st in ipairs(need.cargo) do stacks[#stacks + 1] = st end
  for _, st in ipairs(stacks) do
    if unreadableOf(inv, st.name) then return result("blocked", "receiver_unreadable", { itemId = st.name }) end
  end
  if not inventory.fits(stacks, inv.slots) then return result("wait", "delivery_full") end
end

-- The configured passive path, observed from the dock and never emptied: `probe(inventory) -> boolean` says
-- whether what may arrive fits. ok when it does, a wait (`collector_full` / `delivery_full`, or
-- `need_peripheral`) when not.
local function observeCollector(c, probe)
  local mode = c.cfg.collector
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked end
  local role = mode == "right" and "collector" or "delivery"
  local full = mode == "right" and "collector_full" or "delivery_full"
  -- every role is read from the canonical facing: the collector on the turtle's right is a peripheral side, so
  -- observing it never turns the turtle
  local answer
  local g = c.nav:verifyDock(ROLE[role].facing)
  if g.kind ~= "ok" then
    answer = g
  else
    local inv, absent = receiver(c, role)
    if not inv then
      answer = absent
    else
      answer = probe(inv) and ok() or result("wait", full)
    end
  end
  return answer
end

-- Any product could arrive next: every approved product must fit on its own (one unit of each).
function M.checkCollector(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  local blocked = gate(c, true)
  if blocked then return blocked end
  if c.cfg.collector == "none" or c.cargoList[1] == nil then return ok("none") end
  return observeCollector(c, function(inv)
    for _, product in ipairs(c.cargoList) do
      local one = { name = product, count = 1, stackLimit = M.STACK_LIMITS[product] or 64, identityKnown = true }
      if not inventory.fits({ one }, inv.slots) then return false end
    end
    return true
  end)
end

-- A shearing can spill into the configured right collector. Any of the species' colours may come out of any job
-- (the named cargo only bounds how much one job brings: its largest stack, one unit when none is named), so the
-- pass is checked for the worst assignment of colours to the jobs, exactly.
local function ensureSpill(c, need)
  if need.woolJobs == 0 or c.cfg.collector ~= "right" or #c.cargoList == 0 then return nil end
  local bound = 1
  for _, st in ipairs(need.cargo) do
    if st.count > bound then bound = st.count end
  end
  -- Worst case of the pass: the jobs bring `bound` units each, of any colours. A colour with n jobs on it needs
  -- the empties of ceil((n * bound - room of its partial stacks) / limit); the worst split of the jobs over the
  -- colours is the exact maximum of that sum (a small table over colours and jobs, bounded by MAX_JOBS).
  local limit = 1
  for _, product in ipairs(c.cargoList) do limit = math.max(limit, M.STACK_LIMITS[product] or 64) end
  local r = observeCollector(c, function(inv)
    local best = { [0] = 0 }
    for jobs = 1, need.woolJobs do best[jobs] = -1 end
    for _, product in ipairs(c.cargoList) do
      local room = inventory.partialRoom(inv.slots, product, nil)
      local per = M.STACK_LIMITS[product] or 64
      local nextBest = {}
      for total = 0, need.woolJobs do
        local top = -1
        for n = 0, total do
          if best[total - n] >= 0 then
            local rest = math.max(0, n * bound - room)
            top = math.max(top, best[total - n] + math.ceil(rest / per))
          end
        end
        nextBest[total] = top
      end
      best = nextBest
    end
    return inventory.emptiesFit({ { limit = limit, empties = best[need.woolJobs] } }, inv.slots)
  end)
  if r.kind ~= "ok" then return r end
end

function M.preflight(ctx, rawNeed)
  local c, bad = open(ctx)
  if not c then return bad end
  local need = readNeed(c, rawNeed)
  if not need then return result("error", "bad_need") end
  local blocked = gate(c)
  if blocked then return blocked end
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked end
  local chosen = selection(c)
  local r
  for _, stage in ipairs({ ensureFuel, ensureFeed, ensureShears, ensureBuckets, ensureSpill, ensureCapacity }) do
    r = interrupted(c) or stage(c, need)
    if r then break end
  end
  reselect(c, chosen)
  return r or ok()
end

-- One eligible slot per call: the lowest slot holding an approved product, never the fuel slot or a held slot.
-- The final guards run in this order: drain and dock marker, the fixed receiver (fixture and inventory), the
-- journaled intent, then the slot is looked at without yielding and the one dropDown follows. A receiver that
-- is gone in that last gap is NOT covered by anything the turtle can verify (a drop into air returns true and the item
-- falls, probe d1; a catch below is a builder matter, unverified); what really left is reported by the slot delta, and a
-- receipt that cannot be confirmed afterwards is `delivery_unconfirmed`, never ok.
function M.deliver(ctx)
  local c, bad = open(ctx)
  if not c then return bad, 0 end
  local blocked = gate(c, true)
  if blocked then return blocked, 0 end
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked, 0 end
  local scan = readScan(c)
  if not scan then return unreadable(), 0 end
  local hold = holdSet(c)
  local slot
  for i = 1, scan.size do
    local item = scan.slots[i]
    if item and i ~= FUEL_SLOT and not hold[i] and c.cargo[item.name] then
      slot = i
      break
    end
  end
  if not slot then return ok(), 0 end
  local item = scan.slots[slot]
  docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked, 0 end
  local inv, absent = receiver(c, "delivery")
  if not inv then return absent, 0 end
  local one = { name = item.name, nbt = item.nbt, count = 1, stackLimit = item.maxCount or limitOf(scan, item.name),
    identityKnown = item.maxCount ~= nil }
  if unreadableOf(inv, item.name) then
    return result("blocked", "receiver_unreadable", { itemId = item.name }), 0
  end
  if not inventory.fits({ one }, inv.slots) then return result("wait", "delivery_full", { itemId = item.name, amount = item.count }), 0 end
  local was = held(inv, item.name, item.nbt)
  local chosen = selection(c)
  local action = { kind = "dock", station = 0, op = "deliver", slot = slot, id = item.name, nbt = item.nbt, limit = item.count,
    before = plain(scan), receiverBefore = was }
  local r, sent = transact(c, action, function()
    c.turtle.select(slot)
    if slotIs(c, slot, item) then c.turtle.dropDown() end
  end)
  reselect(c, chosen)
  return r, sent
end

-- The earlier run's dock action, settled from the live inventory; then the canonical facing again.
function M.recover(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  if c.j:latched() then return saveFailed(c.j) end
  local snap = c.j.snap
  if snap.action == nil then
    -- a turn that failed at the dock leaves nav holding it: it is the dock's own, nothing waits for it
    local stuck = c.nav:held()
    if stuck and stuck.post == 0 and stuck.op ~= "forward" then c.nav:releaseHold() end
    local back = ok()
    if snap.phase == "dock" then back = faceHome(c) end
    return back.kind == "ok" and ok("none") or back
  end
  if snap.action.kind ~= "dock" then return result("blocked", "action_foreign", { station = snap.action.station }) end
  if not snap.known then return result("blocked", "unknown_pose") end
  if snap.pending then return result("blocked", "pending_recovery") end
  if snap.post ~= 0 then return result("blocked", "not_at_dock", { station = snap.post }) end
  local r = settle(c, "recover")
  if r.code == "save_failed" or r.code == "inventory_unreadable" then return r end
  local back = faceHome(c)
  if back.kind ~= "ok" then return back end
  return r
end

-- Explicit local decision after a `delivery_unconfirmed`: the operator has dealt with the units that left the
-- turtle (picked them up or found them in the receiver) and clears the latched intent.
function M.clearUnconfirmed(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  if c.j:latched() then return saveFailed(c.j) end
  local action = c.j.snap.action
  if action == nil or not action.unconfirmed then return ok("none") end
  local failed = commit(c, { action = journal.CLEAR })
  if failed then return failed end
  return ok("cleared", { itemId = action.id })
end

-- Explicit local Recover at the dock: the held slots must now be empty.
function M.clearInputHold(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  if c.j:latched() then return saveFailed(c.j) end
  if c.j.snap.action ~= nil then return result("blocked", "action_pending", { station = 0 }) end
  if c.j.snap.inputHold == nil then return ok("none") end
  local back = faceHome(c)
  if back.kind ~= "ok" then return back end
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked end
  local scan = readScan(c)
  if not scan then return unreadable() end
  local still = {}
  for _, slot in ipairs(c.j.snap.inputHold.slots) do
    if scan.slots[slot] ~= nil or not scan.empty[slot] then still[#still + 1] = slot end
  end
  if #still > 0 then return result("blocked", "input_hold_remains", { slots = still }) end
  local failed = commit(c, { inputHold = journal.CLEAR })
  if failed then return failed end
  return ok("cleared")
end

M.validStack = validStack

function M.readScan(ctx)
  local c, bad = open(ctx)
  if not c then return nil, bad end
  local scan = readScan(c)
  if not scan then return nil, unreadable() end
  return scan
end

function M.plainScan(scan)
  return plain(scan)
end

function M.slotDeltas(before, after)
  return deltas({ before = before }, after)
end

-- The lowest slot (never the fuel slot) holding `itemId`, with exactly `exactCount` when given.
function M.supplySlot(scan, itemId, exactCount)
  local slot = ask(function()
    if type(itemId) ~= "string" or (exactCount ~= nil and not isInt(exactCount)) then return nil end
    if type(scan) ~= "table" or type(scan.slots) ~= "table" then return nil end
    local size = isInt(scan.size) and scan.size or journal.MAX_SLOTS
    for i = 1, math.min(size, journal.MAX_SLOTS) do
      local item = scan.slots[i]
      if i ~= FUEL_SLOT and type(item) == "table" and item.name == itemId and (exactCount == nil or item.count == exactCount) then
        return i
      end
    end
  end)
  return slot
end

return M
