-- crop_farm.depot: everything the turtle does at the dock with an inventory: unload product and
-- surplus seed into the chest below, burn fuel from slot 16, draw seed from the optional chest
-- behind, and decide whether a departure is funded. The turtle's own counts are the truth:
-- every transfer is saved as a journal action BEFORE the turtle call, and afterwards (or after a
-- reboot, once the queued call has drained) the action is settled from the live slot counts, so a
-- partial, refused or interrupted transfer is neither repeated nor skipped. A save that fails
-- latches the journal (see crop_farm.journal); nothing is sent to the turtle after that.
-- Fixed-container assumption (plan Task 10 step 6): the delivery and seed chests never change while the
-- service runs. A replacement chest of the same size cannot be told from the original in software.
-- Dock frame: the delivery inventory is "bottom"; the optional collector or seed chest is behind
-- home ("back" while facing home, "front" after a half turn). Never drop() and never dropDown()
-- without a checked inventory below.
-- Results: { kind, code?, detail? } as in the plan. detail carries raw ids internally only.
local util = require("turtle_lib.util")
local inventory = require("turtle_lib.inventory")
local profiles = require("crop_farm.profiles")
local routeMod = require("crop_farm.route")
local config = require("crop_farm.config")
local journal = require("crop_farm.journal")

local copy, isInt = util.copy, util.isInt

local M = {}

local FUEL_SLOT = config.FUEL_SLOT
local observeSeed -- defined with the seed chest below
local MAX_CHEST = 256 -- larger inventories are refused, not scanned

local function result(kind, code, detail) return { kind = kind, code = code, detail = detail } end

local function failOf(why)
  if why == "save_failed" or why == "latched" then return result("error", "save_failed") end
  return result("error", "bad_state", { why = why })
end

local function yield()
  if type(sleep) == "function" then sleep(0) end
end

-- A call into the turtle or a peripheral that may throw: nil on an error, but a termination is
-- never swallowed.
local function protect(fn, ...)
  local ok, a = pcall(fn, ...)
  if ok then return a end
  if a == "Terminated" then error(a, 0) end
  return nil
end

local function method(obj, name, ...)
  local f = obj[name]
  if type(f) ~= "function" then return nil end
  return protect(f, ...)
end

local function checkCtx(ctx)
  if type(ctx) == "table" and type(ctx.deps) == "table" and type(ctx.deps.turtle) == "table"
    and type(ctx.deps.peripheral) == "table" and type(ctx.config) == "table" and type(ctx.profile) == "table"
    and type(ctx.route) == "table" and type(ctx.journal) == "table" and type(ctx.journal.data) == "table"
    and type(ctx.nav) == "table" then
    return nil
  end
  return result("error", "bad_state", { why = "ctx" })
end

local function qualified(ctx, what)
  local q = ctx.deps.dockQualification
  return type(q) == "table" and q[what] == true
end

local function unqualified(what) return result("error", "dock_unqualified", { what = what }) end

-- What the last dock visit saw, only to judge whether a supply trip can help (see canResupply).
local function observe(ctx, key, value)
  ctx.depotObs = ctx.depotObs or {}
  ctx.depotObs[key] = value
end

-- ---------------------------------------------------------------------------------------------
-- The turtle's inventory

-- A turtle Scan with a `complete` flag: every occupied slot readable.
local function scanTurtle(ctx)
  local scan = protect(inventory.scan, ctx.deps.turtle)
  if type(scan) ~= "table" or scan.size ~= 16 or type(scan.slots) ~= "table" or not isInt(scan.free) then return nil end
  local occupied = 0
  for i = 1, scan.size do
    if scan.slots[i] then occupied = occupied + 1 end
  end
  scan.complete = scan.free + occupied == scan.size
  return scan
end

-- The scan as the journal persists it, or nil when a slot is unreadable or malformed.
local function slim(scan)
  if not scan or not scan.complete then return nil end
  local out = { size = scan.size, free = scan.free, slots = {} }
  for i = 1, scan.size do
    local it = scan.slots[i]
    if it then
      if not profiles.validId(it.name) or not profiles.safeInt(it.count) or it.count < 1
        or not journal.validNbt(it.nbt) then
        return nil
      end
      out.slots[i] = { name = it.name, count = it.count, nbt = it.nbt }
    end
  end
  return out
end

local function isSeed(profile, item)
  return profile.seedId ~= nil and item.name == profile.seedId and item.nbt == nil
end

local function countSeeds(ctx, scan)
  local n = 0
  for i = 1, scan.size do
    local it = scan.slots[i]
    if i ~= FUEL_SLOT and it and isSeed(ctx.profile, it) and profiles.safeInt(it.count) then n = n + it.count end
  end
  return n
end

-- Slots to unload: product, and planting items above the seedKeep reserve (kept from the lowest
-- slots up). Fuel (slot 16), reserved seed, components-carrying stacks and anything unexpected stay.
local function deliverables(ctx, scan)
  local profile = ctx.profile
  local keep = profile.seedId and ctx.config.seedKeep or 0
  local plan = {}
  for i = 1, scan.size do
    local it = scan.slots[i]
    if i ~= FUEL_SLOT and it and profiles.validId(it.name) and it.nbt == nil and profiles.safeInt(it.count)
      and it.count >= 1 then
      local n = 0
      if isSeed(profile, it) then
        local held = math.min(it.count, keep)
        keep = keep - held
        n = it.count - held
      elseif profile.outputIds[it.name] == true then
        n = it.count
      end
      if n > 0 then plan[#plan + 1] = { slot = i, count = n } end
    end
  end
  return plan
end

-- Worst cut rows by id: counts add, the smallest stack limit rules.
local function rowsOf(drops)
  local order, byId = {}, {}
  for _, d in ipairs(drops) do
    local r = byId[d.id]
    if r then
      r.count = r.count + d.count
      r.stackLimit = math.min(r.stackLimit, d.stackLimit)
    else
      r = { id = d.id, count = d.count, stackLimit = d.stackLimit }
      byId[d.id] = r
      order[#order + 1] = r
    end
  end
  return order
end

local function dropsOk(profile)
  return profiles.isList(profile.drops) and #profile.drops > 0
end

-- Room in the turtle for the whole worst cut: compatible stack space (same item, no components,
-- proven by getItemSpace) plus independent empty slots, never slot 16. supply/inventory_full when
-- short.
function M.headroom(ctx)
  local bad = checkCtx(ctx)
  if bad then return bad end
  if not dropsOk(ctx.profile) then return result("error", "profile_unqualified", { what = "drops" }) end
  local scan = scanTurtle(ctx)
  if not scan then return result("error", "bad_state", { why = "inventory" }) end
  local free = scan.free
  if protect(ctx.deps.turtle.getItemCount, FUEL_SLOT) == 0 then free = free - 1 end
  local need = 0
  for _, row in ipairs(rowsOf(ctx.profile.drops)) do
    local left = row.count
    for i = 1, scan.size do
      local it = scan.slots[i]
      if left > 0 and i ~= FUEL_SLOT and it and it.name == row.id and it.nbt == nil and isInt(it.space)
        and it.space > 0 then
        left = left - math.min(it.space, left)
      end
    end
    if left > 0 then need = need + math.ceil(left / row.stackLimit) end
  end
  if need > free then return result("supply", "inventory_full", { free = free, need = need }) end
  return result("ok", nil, { free = free, need = need })
end

-- The slot holding a valid planting item: one that gained stock since `before` (a Scan taken
-- before the cut) is preferred; then the lowest valid slot. Never slot 16. nil when none.
function M.seedSlot(ctx, before)
  if checkCtx(ctx) or not ctx.profile.seedId then return nil end
  local scan = scanTurtle(ctx)
  if not scan then return nil end
  local function valid(i, s)
    local it = s.slots and s.slots[i]
    return i ~= FUEL_SLOT and it and isSeed(ctx.profile, it) and profiles.safeInt(it.count) and it.count >= 1
  end
  -- Harvest stock (an observed gain since `before`) comes first, then the existing reserve.
  if type(before) == "table" and type(before.slots) == "table" then
    for i = 1, scan.size do
      if valid(i, scan) then
        local was = valid(i, before) and before.slots[i].count or 0
        if scan.slots[i].count > was then return i end
      end
    end
  end
  for i = 1, scan.size do
    if valid(i, scan) then return i end
  end
  return nil
end

-- ---------------------------------------------------------------------------------------------
-- Chests

-- One look at a peripheral inventory: slot -> { name, count }, or nil when it does not answer as
-- an inventory should. Limits and details are read lazily and cached.
local function survey(inv)
  if type(inv) ~= "table" then return nil end
  local size = method(inv, "size")
  if not isInt(size) or size < 1 or size > MAX_CHEST then return nil end
  local list = method(inv, "list")
  if type(list) ~= "table" then return nil end
  local slots = {}
  for k, v in pairs(list) do
    if not isInt(k) or k < 1 or k > size or type(v) ~= "table" or type(v.name) ~= "string"
      or not profiles.safeInt(v.count) or v.count < 1 then
      return nil
    end
    slots[k] = { name = v.name, count = v.count }
  end
  return { inv = inv, size = size, slots = slots, limits = {}, details = {} }
end

local function slotLimit(s, i)
  if s.limits[i] == nil then
    local v = method(s.inv, "getItemLimit", i)
    s.limits[i] = (profiles.safeInt(v) and v >= 1) and v or false
  end
  return s.limits[i] or nil
end

local function slotDetail(s, i)
  if s.details[i] == nil then
    local d = method(s.inv, "getItemDetail", i)
    local held = s.slots[i]
    s.details[i] = (type(d) == "table" and held and d.name == held.name and d.count == held.count) and d or false
  end
  return s.details[i] or nil
end

-- How many of each want { name, nbt?, count, maxCount } fit: compatible partial stacks (same
-- name and components, proven readable) first, then independent empty slots shared out in turn.
-- An unreadable slot or one without a limit holds nothing.
local function place(s, wants)
  local empties = {}
  for i = 1, s.size do
    if not s.slots[i] then
      local lim = slotLimit(s, i)
      if lim then empties[#empties + 1] = lim end
    end
    if i % 16 == 0 then yield() end
  end
  table.sort(empties, function(a, b) return a > b end)
  local used, placed = 0, {}
  for w, want in ipairs(wants) do
    local left = want.count
    if not profiles.safeInt(want.maxCount) or want.maxCount < 1 then
      placed[w] = 0
    else
      for i, held in pairs(s.slots) do
        if left > 0 and held.name == want.name then
          local d, lim = slotDetail(s, i), slotLimit(s, i)
          if d and lim and d.nbt == want.nbt then
            local cap = math.min(lim, want.maxCount, type(d.maxCount) == "number" and d.maxCount or want.maxCount)
            if cap > held.count then left = left - math.min(cap - held.count, left) end
          end
        end
      end
      while left > 0 and used < #empties do
        used = used + 1
        left = left - math.min(empties[used], want.maxCount)
      end
      placed[w] = want.count - math.max(left, 0)
    end
  end
  return placed
end

local function wrap(ctx, side)
  local p = ctx.deps.peripheral
  if type(p.wrap) ~= "function" then return nil end
  local inv = protect(p.wrap, side)
  return type(inv) == "table" and inv or nil
end

-- The delivery survey, or nil, result.
local function deliveryChest(ctx)
  if not qualified(ctx, "delivery") then return nil, unqualified("delivery") end
  local s = survey(wrap(ctx, "bottom"))
  if not s then
    observe(ctx, "delivery", "none")
    return nil, result("wait", "no_delivery")
  end
  return s
end

-- ---------------------------------------------------------------------------------------------
-- Settling a saved dock action from the live counts

local function clearAction(ctx)
  local ok, why = ctx.journal:commit({ action = false })
  if not ok then return failOf(why) end
end

local function unreconciled(a)
  return result("error", "transfer_unreconciled", { slot = a.slot })
end

local function countIn(s, name)
  local n = 0
  for _, held in pairs(s.slots) do
    if held.name == name then n = n + held.count end
  end
  return n
end

-- deliver and refuel: the source slot holds the same item and lost between none and `count`.
-- The verdict is reached before anything is saved, and saved before it is returned: a delivery the
-- chest does not corroborate becomes a durable receipt (the intent marked unconfirmed, in one write),
-- so a program that dies anywhere in here settles again to the same verdict.
local function settleSource(ctx, a)
  if a.unconfirmed then return result("error", "delivery_unconfirmed", { id = a.id }) end
  local t = ctx.deps.turtle
  local live = protect(t.getItemCount, a.slot)
  if not isInt(live) or live < 0 then return unreconciled(a) end
  if live > 0 then
    local d = protect(t.getItemDetail, a.slot, true)
    if type(d) ~= "table" or d.name ~= a.id or d.nbt ~= a.nbt then return unreconciled(a) end
  end
  local moved = a.before - live
  if moved < 0 or moved > a.count then return unreconciled(a) end
  -- The turtle's slot delta is authoritative; the chest only corroborates. Items that left the
  -- turtle while the chest total (read at the drop) did not grow went somewhere else: the operator
  -- decides, and the receipt holds every dock operation until then.
  if a.op == "deliver" and moved > 0 then
    local post = survey(wrap(ctx, "bottom"))
    if not post or countIn(post, a.id) <= a.chest then
      observe(ctx, "delivery", "none")
      local held = copy(a)
      held.unconfirmed = true
      local ok, why = ctx.journal:commit({ action = held })
      if not ok then return failOf(why) end
      return result("error", "delivery_unconfirmed", { id = a.id, moved = moved })
    end
  end
  local bad = clearAction(ctx)
  if bad then return bad end
  return result("ok", nil, { moved = moved, requested = a.count, op = a.op })
end

-- top_up: only the selected slot may gain, and only the seed. Every other arrival stays aboard and
-- becomes one input_cleanup receipt listing all affected slots (saved in the same write that
-- retires the transfer). A slot that lost anything is unexplained: the transfer is held.
local function settleTopUp(ctx, a)
  local after = slim(scanTurtle(ctx))
  if not after then return result("error", "unreadable_slot") end
  local before = a.before
  local found, moved = {}, 0
  for i = 1, before.size do
    local b, c = before.slots[i], after.slots[i]
    local bc, ac = b and b.count or 0, c and c.count or 0
    if b and (not c or c.name ~= b.name or c.nbt ~= b.nbt or ac < bc) then return unreconciled(a) end
    if c then
      local same = b ~= nil
      if i == a.slot then
        if c.name ~= a.id or c.nbt ~= nil then
          found[#found + 1] = { slot = i, id = c.name, nbt = c.nbt, base = 0 }
        else
          moved = ac - bc
          if moved > a.count then found[#found + 1] = { slot = i, id = c.name, nbt = c.nbt, base = bc + a.count } end
        end
      elseif not b or ac > bc then
        found[#found + 1] = { slot = i, id = c.name, nbt = c.nbt, base = same and bc or 0 }
      end
    end
  end
  if #found > 0 then
    local receipt = found[1]
    receipt.kind = "input_cleanup"
    if #found > 1 then receipt.more = { unpack(found, 2) } end
    local ok, why = ctx.journal:commit({ action = receipt })
    if not ok then return failOf(why) end
    return result("error", "input_cleanup", { slot = receipt.slot, id = receipt.id })
  end
  local bad = clearAction(ctx)
  if bad then return bad end
  return result("ok", nil, { moved = moved, requested = a.count, op = a.op })
end

-- Unexpected arrivals wait for the operator: cleared once no listed slot still holds more of its
-- item than before the draw.
local function settleCleanup(ctx, a)
  local t = ctx.deps.turtle
  local entries = { a }
  for _, e in ipairs(a.more or {}) do entries[#entries + 1] = e end
  for _, e in ipairs(entries) do
    local live = protect(t.getItemCount, e.slot)
    local held = not isInt(live) or live < 0
    if not held and live > 0 then
      local d = protect(t.getItemDetail, e.slot, true)
      held = type(d) ~= "table" or (d.name == e.id and d.nbt == e.nbt and live > e.base)
    end
    if held then return result("error", "input_cleanup", { slot = e.slot, id = e.id }) end
  end
  local bad = clearAction(ctx)
  if bad then return bad end
  return result("ok", nil, { cleared = true })
end

local function settle(ctx)
  local a = ctx.journal.data.action
  if a == nil then return result("ok") end
  if a.kind == "transfer" then
    if a.op == "top_up" then return settleTopUp(ctx, a) end
    return settleSource(ctx, a)
  end
  if a.kind == "input_cleanup" then return settleCleanup(ctx, a) end
  return result("ok", nil, { foreign = true })
end

-- Settles the interrupted dock action, if any, from the live counts after the queued turtle call
-- has drained. Never touches the world. A foreign action (another task's) is left alone.
function M.recover(ctx)
  local bad = checkCtx(ctx)
  if bad then return bad end
  local j = ctx.journal
  if j.latched then return result("error", "save_failed") end
  local d = j.data
  if not d.known then return result("error", "pose_unknown") end
  if d.pending then return result("error", "pending_recovery") end
  local a = d.action
  if a == nil or (a.kind ~= "transfer" and a.kind ~= "input_cleanup") then return result("ok") end
  j:drain()
  return settle(ctx)
end

-- ---------------------------------------------------------------------------------------------
-- Dock operations

-- A settled turtle at the dock with its marker seen, facing home. nil, or the result that says why not.
local function dockReady(ctx)
  local n = ctx.nav
  local blocked = n:ready()
  if blocked then return blocked end
  if not n:atDock() then
    local r = n:verifyDock()
    if r.kind ~= "ok" then return r end
  end
  local r = n:faceDock(0)
  if r.kind ~= "ok" then return r end
  return nil
end

-- Context, interrupted action settled and none left. nil, or the result to return.
local function begin(ctx)
  local bad = checkCtx(ctx)
  if bad then return bad end
  local r = M.recover(ctx)
  if r.kind ~= "ok" then return r end
  if ctx.journal.data.action ~= nil then return result("error", "action_busy") end
  return nil
end

-- Guard, save the intent, run the turtle call, settle from the live counts. guard(action) does the
-- last reads (and may complete the action from them): nil to go on, a result to stop, or nil, true
-- when the live item no longer matches (a stale plan); nothing is saved or called then. Between the
-- guard's last read and the call only the save runs, and a save does not yield.
local function transfer(ctx, action, call, guard)
  if guard then
    local stop, stale = guard(action)
    if stop then return stop end
    if stale then return result("ok", nil, { moved = 0, requested = action.count, op = action.op, stale = true }) end
  end
  local ok, why = ctx.journal:commit({ action = action })
  if not ok then return failOf(why) end
  call()
  return settle(ctx)
end

-- The marker read again and the turtle facing home, immediately before a mutation.
local function freshDock(ctx)
  local r = ctx.nav:verifyDock()
  if r.kind ~= "ok" then return r end
  r = ctx.nav:faceDock(0)
  if r.kind ~= "ok" then return r end
  return nil
end

local function fuelAllowed(ctx, id)
  local listed = false
  for _, allowed in ipairs(ctx.config.fuelItems) do
    if allowed == id then listed = true end
  end
  local q = ctx.deps.dockQualification
  return listed and type(q) == "table" and type(q.fuel) == "table" and q.fuel[id] == true
end

-- Unloads product and surplus seed into the chest below. Each stack is checked against a fresh
-- look at the chest and the dock marker just before its drop; only what provably fits is dropped.
-- Order per drop: capacity look; marker and facing; turtle scan; the endpoint surveyed as an
-- inventory, its total of the item read for the intent; the cargo slot confirmed with calls that do
-- not yield, the whole inventory scanned again for the reserve, the endpoint looked up once more;
-- the intent saved; the drop. A detach after that last lookup shows as delivery_unconfirmed.
function M.deliver(ctx)
  local bad = begin(ctx)
  if bad then return bad end
  local t = ctx.deps.turtle
  local scan = scanTurtle(ctx)
  if not scan then return result("error", "bad_state", { why = "inventory" }) end
  local total = 0
  for _, entry in ipairs(deliverables(ctx, scan)) do
    yield()
    bad = dockReady(ctx)
    if bad then return bad end
    local live = scanTurtle(ctx)
    if not live then return result("error", "bad_state", { why = "inventory" }) end
    local cur
    for _, e in ipairs(deliverables(ctx, live)) do
      if e.slot == entry.slot then cur = e end
    end
    if cur then
      local item = live.slots[cur.slot]
      local s, why = deliveryChest(ctx)
      if not s then return why end
      local cap = place(s, { { name = item.name, count = cur.count, maxCount = item.maxCount } })[1]
      if cap < 1 then
        observe(ctx, "delivery", "full")
        return result("wait", "delivery_full", { id = item.name, moved = total })
      end
      local amount = math.min(cur.count, cap)
      local r = transfer(ctx, { kind = "transfer", op = "deliver", slot = cur.slot, id = item.name, count = amount,
        before = item.count }, function()
        t.select(cur.slot)
        t.dropDown(amount)
      end, function(action)
        local stop = freshDock(ctx)
        if stop then return stop end
        local now = scanTurtle(ctx)
        if not now then return result("error", "bad_state", { why = "inventory" }) end
        local held = now.slots[cur.slot]
        local fresh = false
        if held and held.name == item.name and held.count == item.count then
          for _, e in ipairs(deliverables(ctx, now)) do
            if e.slot == cur.slot and e.count >= amount then fresh = true end
          end
        end
        if not fresh then return nil, true end
        -- The endpoint answers as an inventory now, and its total is the one the drop is judged by.
        local at = survey(wrap(ctx, "bottom"))
        if not at then
          observe(ctx, "delivery", "none")
          return result("wait", "no_delivery")
        end
        action.chest = countIn(at, item.name)
        -- The whole inventory again: what the survey let go of is not delivered, and the seed reserve must
        -- still be whole after this drop.
        local last = scanTurtle(ctx)
        local allowed = false
        if last then
          for _, e in ipairs(deliverables(ctx, last)) do
            if e.slot == cur.slot and e.count >= amount then allowed = true end
          end
        end
        if not allowed then return nil, true end
        -- The endpoint is still there and still an inventory (the last yielding read).
        -- A detach after this look is caught by the delivery receipt, not here.
        local again = wrap(ctx, "bottom")
        if not again or type(again.size) ~= "function" or type(again.list) ~= "function"
          or protect(again.size) ~= at.size then
          observe(ctx, "delivery", "none")
          return result("wait", "no_delivery")
        end
        -- Last: the cargo slot did not change since the survey. These two reads are the only turtle calls after the
        -- final scan and the endpoint's size() (getItemDetail without the detail flag and getItemCount do not
        -- yield), so nothing can change the slot between this comparison and the dropDown.
        local d = protect(t.getItemDetail, cur.slot)
        if protect(t.getItemCount, cur.slot) ~= item.count or type(d) ~= "table" or d.name ~= item.name
          or d.nbt ~= nil then
          return nil, true
        end
        return nil
      end)
      if r.kind ~= "ok" then return r end
      if r.detail.stale then return result("wait", "stale_slot", { slot = cur.slot }) end
      total = total + r.detail.moved
      if r.detail.moved < cur.count then
        observe(ctx, "delivery", "full")
        return result("wait", "delivery_full", { id = item.name, moved = total, remaining = cur.count - r.detail.moved })
      end
    end
  end
  return result("ok", nil, { moved = total })
end

-- Burns fuel from slot 16 one item at a time until the level reaches `target`. The item is
-- checked against the whitelist (and the qualified fuel ids) before every burn.
function M.refuel(ctx, target)
  local bad = begin(ctx)
  if bad then return bad end
  if not profiles.safeInt(target) or target < 0 then return result("error", "bad_request", { why = "target" }) end
  local t = ctx.deps.turtle
  local level = protect(t.getFuelLevel)
  if level == "unlimited" then return result("ok", nil, { fuel = level }) end
  local limit = protect(t.getFuelLimit)
  if not isInt(level) or level < 0 then return result("error", "bad_state", { why = "fuel" }) end
  if isInt(limit) and target > limit then return result("error", "fuel_cap", { floor = target, limit = limit }) end
  local burned = 0
  for _ = 1, 65 do
    if level >= target then return result("ok", nil, { fuel = level, burned = burned }) end
    yield()
    local count = protect(t.getItemCount, FUEL_SLOT)
    if not isInt(count) or count < 1 then
      observe(ctx, "fuel", 0)
      return result("wait", "need_fuel", { cause = "none", have = level, need = target })
    end
    local d = protect(t.getItemDetail, FUEL_SLOT, true)
    local id = type(d) == "table" and d.name or nil
    local fuelOk = id ~= nil and d.nbt == nil and fuelAllowed(ctx, id)
    if not fuelOk then
      observe(ctx, "fuel", 0)
      return result("wait", "need_fuel", { cause = "wrong_item", have = level, need = target })
    end
    observe(ctx, "fuel", count)
    bad = dockReady(ctx)
    if bad then return bad end
    local r = transfer(ctx, { kind = "transfer", op = "refuel", slot = FUEL_SLOT, id = id, count = 1, before = count },
      function()
        t.select(FUEL_SLOT)
        t.refuel(1)
      end, function()
        local stop = freshDock(ctx)
        if stop then return stop end
        local now = protect(t.getItemDetail, FUEL_SLOT, true)
        if type(now) ~= "table" or now.name ~= id or now.nbt ~= nil or now.count ~= count or not fuelAllowed(ctx, id) then
          observe(ctx, "fuel", 0)
          return result("wait", "need_fuel", { cause = "wrong_item", have = level, need = target })
        end
        return nil
      end)
    if r.kind ~= "ok" then return r end
    if r.detail.moved == 0 then
      return result("wait", "need_fuel", { cause = "refused", have = level, need = target })
    end
    burned = burned + r.detail.moved
    observe(ctx, "fuel", count - r.detail.moved)
    level = protect(t.getFuelLevel)
    if level == "unlimited" then return result("ok", nil, { fuel = level, burned = burned }) end
    if not isInt(level) or level < 0 then return result("error", "bad_state", { why = "fuel" }) end
  end
  return result("wait", "need_fuel", { cause = "refused", have = level, need = target })
end

local function sameSlots(a, b)
  for i, v in pairs(a) do
    if not b[i] or b[i].name ~= v.name or b[i].count ~= v.count then return false end
  end
  for i in pairs(b) do
    if not a[i] then return false end
  end
  return true
end

-- Every slot of the seed chest must hold the plain planting item: a mixed chest is never drawn
-- from, because suck takes whatever is first. total, or nil, cause.
local function seedSource(ctx, s)
  local total = 0
  for i, held in pairs(s.slots) do
    if held.name ~= ctx.profile.seedId then return nil, "invalid_source" end
    local d = slotDetail(s, i)
    if not d or d.nbt ~= nil then return nil, "invalid_source" end
    total = total + held.count
  end
  if total == 0 then return nil, "empty_source" end
  return total
end

-- Records whether the seed chest (read from home, no turn) holds usable stock now.
observeSeed = function(ctx)
  if not ctx.profile.seedId or ctx.config.collector ~= "seed_only" then return end
  local s = survey(wrap(ctx, "back"))
  observe(ctx, "seed", (s and seedSource(ctx, s)) and "available" or "none")
end

-- Records the usable fuel in slot 16 (what a burn could use), without burning.
local function observeFuel(ctx)
  local t = ctx.deps.turtle
  local count = protect(t.getItemCount, FUEL_SLOT)
  local d = isInt(count) and count > 0 and protect(t.getItemDetail, FUEL_SLOT, true) or nil
  local ok = type(d) == "table" and d.nbt == nil and fuelAllowed(ctx, d.name)
  observe(ctx, "fuel", ok and count or 0)
end

-- Draws planting stock from the seed-only chest up to seedKeep. The chest is read from home
-- without turning; the turtle turns only when stock is below seedKeep and the whole chest is valid.
-- ok { moved }; wait seed_source { cause } when nothing could be drawn; error for state, a save
-- failure or an unexpected arrival (input_cleanup).
function M.topUp(ctx)
  local bad = begin(ctx)
  if bad then return bad end
  local profile, cfg, t = ctx.profile, ctx.config, ctx.deps.turtle
  if not profile.seedId or cfg.collector ~= "seed_only" then return result("ok", nil, { moved = 0 }) end
  bad = dockReady(ctx)
  if bad then return bad end
  local scan = scanTurtle(ctx)
  if not scan then return result("error", "bad_state", { why = "inventory" }) end
  local need = cfg.seedKeep - countSeeds(ctx, scan)
  if need <= 0 then
    observeSeed(ctx)
    return result("ok", nil, { moved = 0 })
  end
  -- Drawing needs evidence that a draw cannot alter slot 16, and that the chest in front is the
  -- one surveyed from behind; without either the turtle never turns.
  if not (qualified(ctx, "seedInput") and qualified(ctx, "seedIsolation") and qualified(ctx, "seedSourceFixed")) then
    observeSeed(ctx)
    return result("wait", "seed_source", { cause = "unqualified" })
  end

  local s = survey(wrap(ctx, "back"))
  if not s then
    observe(ctx, "seed", "none")
    return result("wait", "seed_source", { cause = "no_source" })
  end
  local total, cause = seedSource(ctx, s)
  if not total then
    observe(ctx, "seed", "none")
    return result("wait", "seed_source", { cause = cause })
  end

  -- The selected slot must take the whole draw: a slot with this seed and room, else an empty one.
  local slot, space
  for i = 1, scan.size do
    local it = scan.slots[i]
    if i ~= FUEL_SLOT and it and isSeed(profile, it) and isInt(it.space) and it.space > 0 then
      slot, space = i, it.space
      break
    end
  end
  if not slot and profiles.safeInt(profile.seedStack) then
    for i = 1, scan.size do
      if i ~= FUEL_SLOT and not scan.slots[i] and protect(t.getItemCount, i) == 0 then
        slot, space = i, profile.seedStack
        break
      end
    end
  end
  if not slot then return result("wait", "seed_source", { cause = "no_slot" }) end
  local limit = math.min(need, space, total, config.SUCK_MAX)

  local r = ctx.nav:faceDock(2)
  if r.kind ~= "ok" then return r end
  -- At the front: the same chest with the same contents as the survey, before anything is drawn.
  local front = survey(wrap(ctx, "front"))
  if not front or not sameSlots(front.slots, s.slots) or not seedSource(ctx, front) then
    local back = ctx.nav:faceDock(0)
    if back.kind ~= "ok" then return back end
    return result("wait", "seed_source", { cause = "source_changed" })
  end
  local before = slim(scanTurtle(ctx))
  if not before then
    local back = ctx.nav:faceDock(0)
    if back.kind ~= "ok" then return back end
    return result("error", "unreadable_slot")
  end
  local done = transfer(ctx, { kind = "transfer", op = "top_up", slot = slot, id = profile.seedId, count = limit,
    before = before }, function()
    t.select(slot)
    t.suck(limit)
  end)
  local back = ctx.nav:faceDock(0)
  if done.kind ~= "ok" then return done end
  if back.kind ~= "ok" then return back end
  observeSeed(ctx)
  return done
end

-- ---------------------------------------------------------------------------------------------
-- Preflight

-- Eligible output of one cut, as wants for a chest.
local function wantsOf(rows, keep, gap, seedId)
  local wants = {}
  for _, row in ipairs(rows) do
    local n = row.count
    if row.id == seedId then n = n - (gap or 0) end
    if keep(row.id) and n > 0 then wants[#wants + 1] = { name = row.id, count = n, maxCount = row.stackLimit } end
  end
  return wants
end

local function fitsAll(s, wants)
  local placed = place(s, wants)
  for i, want in ipairs(wants) do
    if placed[i] < want.count then return false end
  end
  return true
end

-- At home before a departure for visit nextVisit: settles interrupted work, unloads, burns fuel up
-- to the floor, draws seed, then checks room for the next cut (turtle, delivery, collector).
-- ok { fuel, floor, seeds }; wait codes: delivery_full, no_delivery, need_fuel, out_of_seed,
-- inventory_full, collector_full, no_collector; errors need an operator or evidence.
function M.preflight(ctx, nextVisit)
  local bad = checkCtx(ctx)
  if bad then return bad end
  local cfg, profile = ctx.config, ctx.profile
  local floor, why = routeMod.fuelFloor(ctx.route, profile, nextVisit, cfg.fuelMargin)
  if not floor then return result("error", "bad_request", { why = why }) end
  if not dropsOk(profile) then return result("error", "profile_unqualified", { what = "drops" }) end

  -- The dock qualifications first: nothing is delivered, burned or drawn while one is missing.
  bad = M.cropGate(ctx)
  if bad.kind ~= "ok" then return bad end
  bad = begin(ctx) or dockReady(ctx)
  if bad then return bad end
  local r = M.deliver(ctx)
  if r.kind ~= "ok" then return r end
  observeFuel(ctx)
  r = M.refuel(ctx, floor)
  if r.kind ~= "ok" then return r end
  local fuel = r.detail.fuel

  local seeds = 0
  if profile.seedId then
    local scan = scanTurtle(ctx)
    if not scan then return result("error", "bad_state", { why = "inventory" }) end
    seeds = countSeeds(ctx, scan)
    local cause
    if seeds < cfg.seedKeep and cfg.collector == "seed_only" then
      r = M.topUp(ctx)
      -- Only the optional seed chest being unusable may pass; a blocked turn or a state error stops.
      if r.kind ~= "ok" and not (r.kind == "wait" and r.code == "seed_source") then return r end
      cause = r.detail and r.detail.cause
      scan = scanTurtle(ctx)
      if not scan then return result("error", "bad_state", { why = "inventory" }) end
      seeds = countSeeds(ctx, scan)
    end
    if seeds >= cfg.seedKeep or cfg.collector ~= "seed_only" then observeSeed(ctx) end
    -- One valid planting item admits a cut or repair; seedKeep is only the retention target.
    if seeds < 1 then return result("wait", "out_of_seed", { cause = cause or "none" }) end
  end

  r = M.headroom(ctx)
  if r.kind == "supply" then return result("wait", "inventory_full", r.detail) end
  if r.kind ~= "ok" then return r end

  local rows = rowsOf(profile.drops)
  local s, held = deliveryChest(ctx)
  if not s then return held end
  -- Planting items still short of the reserve are kept, not delivered: only the rest is output.
  local gap = profile.seedId and math.max(0, cfg.seedKeep - seeds) or 0
  local product = wantsOf(rows, function(id) return profile.outputIds[id] == true or id == profile.seedId end, gap,
    profile.seedId)
  if not fitsAll(s, product) then
    observe(ctx, "delivery", "full")
    return result("wait", "delivery_full", { cause = "next_cut" })
  end
  observe(ctx, "delivery", "ok")

  if cfg.collector == "catch" then
    if not qualified(ctx, "collector") then return unqualified("collector") end
    local c = survey(wrap(ctx, "back"))
    if not c then return result("wait", "no_collector") end
    if not fitsAll(c, wantsOf(rows, function() return true end)) then return result("wait", "collector_full") end
  end
  return result("ok", nil, { fuel = fuel, floor = floor, seeds = seeds })
end

-- Can a trip to the dock help with this wait code? From the last dock visit's observations only;
-- the fresh dock result decides on arrival. Unknown codes and no observation: no.
function M.canResupply(ctx, code)
  if type(ctx) ~= "table" or type(ctx.depotObs) ~= "table" then return false end
  local obs = ctx.depotObs
  if code == "inventory_full" then return obs.delivery == "ok" end
  if code == "out_of_seed" then
    return obs.seed == "available" and type(ctx.deps) == "table" and type(ctx.config) == "table" and ctx.config.collector == "seed_only"
      and qualified(ctx, "seedInput") and qualified(ctx, "seedIsolation") and qualified(ctx, "seedSourceFixed")
  end
  if code == "need_fuel" then return isInt(obs.fuel) and obs.fuel > 0 end
  return false
end

-- What the crop visit shares with the dock code: the result shape, the save-failure mapping and the
-- pack as the journal persists it (nil when a slot is unreadable).
-- The dock qualifications the crop path itself needs, rechecked before a crop action is retried or started (the dock
-- preflight only runs at the start of a pass, and a saved visit resumes without it): the delivery chest, and the
-- collector when the config uses one. Nothing is touched and nothing is cleared: the saved action stays.
function M.cropGate(ctx)
  local bad = checkCtx(ctx)
  if bad then return bad end
  if not qualified(ctx, "delivery") then return unqualified("delivery") end
  if ctx.config.collector == "catch" and not qualified(ctx, "collector") then return unqualified("collector") end
  return result("ok")
end

M.shared = {
  result = result,
  failOf = failOf,
  slimScan = function(ctx) return slim(scanTurtle(ctx)) end,
}

return M
