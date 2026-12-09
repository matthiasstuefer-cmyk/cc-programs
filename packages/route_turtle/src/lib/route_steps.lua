-- Route turtle single-step executors: take, drop, redstone, wait, dig, place, attack,
-- equip and refuel, run where the turtle stands. route_job owns the interpreter (step
-- order, pose checks, travel, resume); it passes a run r = { ctx, st, cfg, sleep, save }.
-- Every executor returns true, or false, { reason, ... }. resume: the step may have been
-- interrupted by a reboot, so it re-checks what already happened instead of repeating it.
-- r also carries now, and optionally pullEvent/startTimer (event waits) from the ctx.
local route_cond = require("src.lib.route_cond")
local route_pose = require("src.lib.route_pose")
local route_travel = require("src.lib.route_travel")
local route_util = require("src.lib.route_util")

local M = {}
-- Event that wakes an event-only wait so it sees ctx.abort at once.
M.ABORT_EVENT = "route_abort"

local STACK = route_util.STACK
local SLOTS = route_util.SLOTS
local DIRS = route_util.DIRS
local copy = route_util.copy
local infoMatches = route_util.itemMatches

function M.fail(reason, extra)
  local f = extra or {}
  f.reason = reason
  return false, f
end
local fail = M.fail

function M.aborted(r)
  return type(r.ctx.abort) == "function" and r.ctx.abort() == true
end

-- Sleeps secs in slices of at most 1 s, stopping early on abort.
function M.sleep(r, secs)
  local left = secs
  while left > 0 do
    if M.aborted(r) then
      return fail("aborted")
    end
    local slice = math.min(1, left)
    r.sleep(slice)
    r.worked = true -- a loop round that slept is not a busy spin
    left = left - slice
  end
  return true
end

-- Saves the job state: true, or false, { reason = "save_failed" }.
function M.save(r)
  local ok = r.save()
  if not ok then
    return fail("save_failed")
  end
  return true
end
local save = M.save

-- The known pose, or nil (stationary jobs may run without one).
function M.poseNow(r)
  local pose = r.ctx.pose
  return pose and pose:known() and pose:get() or nil
end

local function emptySlot(t)
  for slot = 1, SLOTS do
    if t.getItemCount(slot) == 0 then
      return slot
    end
  end
  return nil
end

-- Detail of slot (with tags when item is a "#tag"), or nil.
local function detail(t, slot, item)
  local d = t.getItemDetail(slot)
  if d and item ~= nil and item:sub(1, 1) == "#" then
    d = t.getItemDetail(slot, true) or d
  end
  return d
end

-- Count of items in slot that match item (nil = any).
local function slotMatch(t, slot, item)
  local d = detail(t, slot, item)
  return d and infoMatches(d, item) and d.count or 0
end

M.emptySlot = emptySlot
M.detail = detail
M.slotMatch = slotMatch

function M.countMatching(t, item)
  local n = 0
  for slot = 1, SLOTS do
    n = n + slotMatch(t, slot, item)
  end
  return n
end
local countMatching = M.countMatching

-- Matching items per name: { [name] = count }.
function M.countByName(t, item)
  local out = {}
  for slot = 1, SLOTS do
    local d = detail(t, slot, item)
    if d and infoMatches(d, item) then
      out[d.name] = (out[d.name] or 0) + d.count
    end
  end
  return out
end

local function findSlot(t, item)
  for slot = 1, SLOTS do
    if slotMatch(t, slot, item) > 0 then
      return slot
    end
  end
  return nil
end

M.findSlot = findSlot

-- Failures a supply/deposit trip passes on as they are: the job cannot go on anyway.
local TRIP_KEEPS = { aborted = true, unknown_pose = true, save_failed = true }

-- A trip that fails inside a step that has started: the step ends with its own resumable
-- reason (out_of_items, inventory_full; shape_low_fuel for a shape that lacks fuel) and
-- the trip's reason as detail, so the job state is kept and the low_fuel divert (which
-- clears it) never runs. Returns false, failure.
function M.tripFailure(f, reason, inShape)
  if TRIP_KEEPS[f.reason] then
    return false, f
  end
  return fail((inShape and f.reason == "low_fuel") and "shape_low_fuel" or reason,
    { trip = f.reason, item = f.item, need = f.need, fuel = f.fuel, detail = f.detail })
end

-- The deposit hook for a take or dig step that found no free slot: true after a trip
-- (back at the same pose and facing; at least one slot is free), or false, failure (the
-- resumable inventory_full with the trip's reason); false, nil without a hook. keep and
-- keepSlots: what the step itself holds (route_supply.unload).
function M.makeRoom(r, keep, keepSlots)
  if type(r.unload) ~= "function" then
    return false, nil
  end
  local ok, f = r.unload({ keep = keep, keepSlots = keepSlots })
  if not ok then
    local _, tf = M.tripFailure(f, "inventory_full")
    return false, tf
  end
  return true
end

-- A slot holding item, fetching it with the supply hook (r.restock) when the turtle has
-- none: slot, or nil, failure (missing_item without a hook; with one, the resumable
-- out_of_items). count: how many to fetch (default as much as fits, up to one stack).
function M.itemSlot(r, item, count)
  local slot = findSlot(r.ctx.turtle, item)
  if slot or type(r.restock) ~= "function" then
    return slot, slot == nil and { reason = "missing_item", item = item } or nil
  end
  local ok, f = r.restock({ [item] = count or STACK }, { require = item })
  if not ok then
    local _, tf = M.tripFailure(f, "out_of_items")
    return nil, tf
  end
  slot = findSlot(r.ctx.turtle, item)
  return slot, slot == nil and { reason = "out_of_items", item = item } or nil
end

-- Saves the matching count (in all and per name) before a take or drop.
local function noteBefore(r, s, count)
  r.st.before = { count = count, items = M.countByName(r.ctx.turtle, s.item) }
  return save(r)
end

function M.take(r, s, resume)
  local t, d = r.ctx.turtle, DIRS[s.dir]
  if not (resume and r.st.before) then
    local ok, f = noteBefore(r, s, countMatching(t, s.item))
    if not ok then
      return ok, f
    end
  end
  local before = r.st.before.count
  local target = s.amount == "all" and math.huge or before + s.amount
  -- Non-matching items sucked are held aside and returned when the step ends. The aside
  -- list and a slot snapshot are saved before every suck, so a reboot loses neither.
  local aside, result = {}, nil
  local function noteAside(snap)
    for slot = 1, SLOTS do
      local gained = t.getItemCount(slot) - (snap[slot] or 0)
      if gained > 0 and slotMatch(t, slot, s.item) == 0 then
        aside[slot] = (aside[slot] or 0) + gained
      end
    end
  end
  if resume and r.st.take then
    aside = copy(r.st.take.aside)
    noteAside(r.st.take.snap)
  end
  for _ = 1, r.cfg.maxSucks do
    local have = countMatching(t, s.item)
    if have >= target then
      result = true
      break
    end
    local snap = {}
    for slot = 1, SLOTS do
      snap[slot] = t.getItemCount(slot)
    end
    r.st.take = { aside = copy(aside), snap = snap }
    local saved, sf = save(r)
    if not saved then
      return saved, sf
    end
    local ok, why = t[d.suck](math.min(STACK, target - have))
    if ok then
      noteAside(snap)
    else
      local full = (type(why) == "string" and why:find("space") ~= nil) or (not emptySlot(t) and why ~= "No items to take")
      -- Full: a deposit trip that keeps what this take holds, then suck again (bounded by
      -- maxSucks). Without an item filter everything is the take's, so no trip.
      local tripped, tf = false, nil
      if full and s.item then
        tripped, tf = M.makeRoom(r, { [s.item] = math.huge }, aside)
        if not tripped and r.st.trip then
          return false, tf -- not back where it took: resume travels back first
        end
      end
      if not tripped then
        if full then
          result = tf or { reason = "inventory_full" }
          result.got = have - before
        elseif s.amount == "all" then
          result = true
        else
          result = { reason = "not_enough_items", got = have - before }
        end
        break
      end
    end
  end
  result = result or { reason = "take_limit" }
  local now = {}
  for slot = 1, SLOTS do
    now[slot] = t.getItemCount(slot)
  end
  r.st.take = { aside = copy(aside), snap = now }
  local saved, sf = save(r)
  if not saved then
    return saved, sf
  end
  for slot, n in pairs(aside) do
    -- Never more than the slot still holds of a non-matching item: a return interrupted
    -- by a reboot is not repeated in full.
    local left = slotMatch(t, slot, s.item) == 0 and math.min(n, t.getItemCount(slot)) or 0
    if left > 0 then
      local had = t.getItemCount(slot)
      t.select(slot)
      if not t[d.drop](left) or had - t.getItemCount(slot) < left then
        return fail("cannot_return_items", { slot = slot })
      end
    end
  end
  if result == true then
    return true
  end
  return false, result
end

function M.drop(r, s, resume)
  local t, d = r.ctx.turtle, DIRS[s.dir]
  if not (resume and r.st.before) then
    local have = countMatching(t, s.item)
    if s.amount ~= "all" and have < s.amount then
      return fail("not_enough_items", { have = have })
    end
    local ok, f = noteBefore(r, s, have)
    if not ok then
      return ok, f
    end
  end
  local target = s.amount == "all" and 0 or math.max(0, r.st.before.count - s.amount)
  for slot = 1, SLOTS do
    local have = countMatching(t, s.item)
    if have <= target then
      break
    end
    local n = slotMatch(t, slot, s.item)
    if n > 0 then
      t.select(slot)
      local want = math.min(n, have - target)
      -- drop(n) is true when only part went in: check the slot fell by the full amount.
      if not t[d.drop](want) or n - t.getItemCount(slot) < want then
        return fail("target_full", { dropped = r.st.before.count - countMatching(t, s.item) })
      end
    end
  end
  if countMatching(t, s.item) > target then
    return fail("not_enough_items")
  end
  return true
end

-- How many items of each slot a refuel from the inventory may burn: everything beyond
-- what the job still needs (r.keepCaps, the deposit's keep rule: { [item or "#tag"] =
-- count }). Without the hook every item may burn.
local function burnable(r, t)
  local out, left, tags = {}, {}, false
  local caps = type(r.keepCaps) == "function" and r.keepCaps() or {}
  for item, n in pairs(caps) do
    left[item], tags = n, tags or item:sub(1, 1) == "#"
  end
  for slot = 1, SLOTS do
    local n = t.getItemCount(slot)
    local info = n > 0 and next(left) ~= nil and (tags and t.getItemDetail(slot, true) or t.getItemDetail(slot))
    local keep = 0
    if info then
      for item, l in pairs(left) do
        if keep < n and l > 0 and infoMatches(info, item) then
          local k = math.min(l, n - keep)
          left[item], keep = l - k, keep + k
        end
      end
    end
    out[slot] = n - keep
  end
  return out
end

-- Refuels to min. fromFront (at a fuel place): only from the inventory in front, burning
-- just the items sucked into empty slots, never cargo. Otherwise from the turtle inventory,
-- never burning items the job still needs (burnable).
function M.refuelTo(r, min, fromFront)
  local t = r.ctx.turtle
  local level = t.getFuelLevel
  if level() == "unlimited" then
    return true
  end
  if type(t.getFuelLimit) == "function" and type(t.getFuelLimit()) == "number" then
    min = math.min(min, t.getFuelLimit())
  end
  local spare = not fromFront and burnable(r, t) or {}
  for slot = 1, fromFront and 0 or SLOTS do
    if level() >= min then
      break
    end
    local n = spare[slot] or 0
    if n > 0 then
      t.select(slot)
      while n > 0 and level() < min and t.refuel(1) do
        n = n - 1
      end
    end
  end
  -- Suck into an empty selected slot, then burn and return only what the suck added
  -- (it may merge into other slots too), so cargo of the same item is never burned.
  for _ = 1, fromFront and r.cfg.maxSucks or 0 do
    local slot = level() < min and emptySlot(t)
    if not slot then
      break
    end
    local snap = {}
    for i = 1, SLOTS do
      snap[i] = t.getItemCount(i)
    end
    t.select(slot)
    if not t.suck() then
      break
    end
    local spare = false
    for i = 1, SLOTS do
      local gained = t.getItemCount(i) - snap[i]
      if gained > 0 then
        t.select(i)
        while gained > 0 and level() < min and t.refuel(1) do
          gained = gained - 1
        end
        if gained > 0 then
          spare = true
          t.drop(gained) -- the rest goes back, fuel or not
        end
      end
    end
    if spare and level() < min then
      break -- not fuel
    end
  end
  if level() >= min then
    return true
  end
  return fail("not_enough_fuel", { fuel = level(), min = min })
end

-- Condition env without an enclosing wait/loop: no snapshot, no rounds.
function M.baseEnv(r)
  return { turtle = r.ctx.turtle, redstone = r.ctx.redstone or redstone, peripheral = r.ctx.peripheral or peripheral,
    now = r.now, rounds = 0, startedAt = r.now() }
end

-- Waits until cond holds. Redstone-only conditions sleep on events: any event re-checks,
-- M.ABORT_EVENT wakes it for an abort, and with ctx.abort set a coarse conditionPoll timer
-- also re-checks so an abort is seen even if nobody queues the event. Other conditions are
-- checked every cfg.conditionPoll s in abortable 1 s slices. timeout (s, counted from
-- startedAt) fails with wait_timeout.
function M.waitFor(r, cond, env, timeout, startedAt)
  local events = route_cond.events(cond)
  local timer
  local function done(...)
    if timer and type(r.cancelTimer) == "function" then
      r.cancelTimer(timer)
    end
    return ...
  end
  while true do
    local ok, err = route_cond.check(cond, env)
    if ok then
      return done(true)
    elseif ok == nil then
      return done(fail(err))
    elseif M.aborted(r) then
      return done(fail("aborted"))
    end
    local left = timeout and startedAt + timeout - r.now()
    if left and left <= 0 then
      return done(fail("wait_timeout"))
    end
    if events then
      if not timer then
        local secs = left
        if type(r.ctx.abort) == "function" then
          secs = math.min(secs or math.huge, r.cfg.conditionPoll)
        end
        if secs then
          timer = r.startTimer(secs)
        end
      end
      local ev, id = (r.pullEvent or os.pullEvent)()
      r.worked = true
      if ev == "timer" and id == timer then
        timer = nil
      end
    else
      local paused, f = M.sleep(r, math.min(r.cfg.conditionPoll, left or math.huge))
      if not paused then
        return done(paused, f)
      end
    end
  end
end

-- The condition a legacy wait { what = redstone|block|inventory } waits for.
local function legacyCond(s)
  if s.what == "redstone" then
    return { k = "redstone", side = s.side, on = s.state }
  elseif s.what == "block" then
    if not s.present then
      return { k = "block", dir = s.dir, is = route_cond.AIR }
    end
    return { k = "block", dir = s.dir, is = s.name, isNot = s.name == nil and route_cond.AIR or nil }
  end
  return { k = "inv", dir = s.dir, item = s.item, atLeast = s.atLeast, atMost = s.atMost }
end

-- wait { what = time|redstone|block|inventory }. Condition waits (untilCond) need the job
-- state's snapshot, so route_job runs them through waitFor.
function M.wait(r, s)
  if s.what == "time" then
    return M.sleep(r, s.secs)
  end
  return M.waitFor(r, legacyCond(s), M.baseEnv(r), nil, r.now())
end

function M.redstone(r, s)
  local rs = r.ctx.redstone or redstone
  if type(rs) ~= "table" then
    return fail("no_redstone")
  end
  rs.setOutput(s.side, s.mode ~= "off")
  if s.mode == "pulse" then
    local ok, f = M.sleep(r, s.secs)
    rs.setOutput(s.side, false) -- the pulse always ends, even on abort
    return ok, f
  end
  return true
end

function M.dig(r, s, resume)
  local t, d = r.ctx.turtle, DIRS[s.dir]
  local ok, info = t[d.inspect]()
  if not ok then
    if resume then
      return true -- after a reboot, air means the dig happened
    end
    return fail("nothing_to_dig")
  end
  if not infoMatches(info, s.item) then
    return fail("unexpected_block", { block = info.name })
  end
  if route_travel.isProtected(info, r.ctx.cfg) then
    return fail("protected_block", { block = info.name })
  end
  if not emptySlot(t) then
    -- No free slot: a deposit trip, or (no hook, e.g. a stationary job) the resumable
    -- inventory_full; the drop never falls into the world.
    local tripped, tf = M.makeRoom(r)
    if tripped then
      return M.dig(r, s, resume) -- back at the same pose with a free slot: inspect again
    end
    return false, tf or { reason = "inventory_full" }
  end
  if not t[d.dig]() then
    return fail("dig_failed", { block = info.name })
  end
  return true
end

function M.place(r, s, resume)
  local t, d = r.ctx.turtle, DIRS[s.dir]
  if resume then
    local ok, info = t[d.inspect]()
    if ok and infoMatches(info, s.item) then
      return true
    end
  end
  local slot, sf
  if s.item then
    slot, sf = M.itemSlot(r, s.item)
  elseif t.getItemCount(t.getSelectedSlot()) > 0 then
    slot = t.getSelectedSlot()
  end
  if not slot then
    return false, sf or { reason = "missing_item" }
  end
  t.select(slot)
  if not t[d.place]() then
    return fail("place_failed")
  end
  return true
end

function M.attack(r, s)
  if r.ctx.turtle[DIRS[s.dir].attack]() then
    r.worked = true -- it hit something; nothing to hit is not an error
  end
  return true
end

function M.equip(r, s, resume)
  if resume then
    return fail("cannot_resume")
  end
  local t = r.ctx.turtle
  local slot = findSlot(t, s.item)
  if not slot then
    return fail("missing_item", { item = s.item })
  end
  t.select(slot)
  if not t[s.side == "left" and "equipLeft" or "equipRight"]() then
    return fail("equip_failed")
  end
  return true
end

-- Direction a blocked move would dig, per move op (back cannot see what is behind it).
local MOVE_DIG = { forward = "front", up = "up", down = "down", back = false }
local MAX_DIGS = 16 -- digs per move: a column of falling sand or gravel

local samePose = route_util.samePose

-- One journaled move or turn where the turtle stands (pattern and job move steps). A
-- blocked move waits and retries (cfg.patternRetries times, cfg.patternWait apart) and
-- never detours. opts.allowDig: a solid block in the way is dug through M.dig (inspect,
-- protected blocks never, room for the drop) and the move tried again. opts.blocked: the
-- failure reason when it stays blocked (default "pattern_blocked"). resume: the move may
-- have happened before a reboot; r.st.at is the pose before it.
function M.move(r, op, resume, opts)
  opts = opts or {}
  local pose = r.ctx.pose
  if not pose:known() then
    return fail("unknown_pose")
  end
  if resume then
    local p = pose:get()
    if samePose(p, route_pose.nextPose(r.st.at, op)) then
      return true
    end
    if not samePose(p, r.st.at) then
      return fail("cannot_resume")
    end
  end
  -- Waits and digs are counted apart: a successful dig is followed by a move attempt that
  -- uses up no retry (a falling block may need several digs, bounded by MAX_DIGS).
  local waits, digs = 0, 0
  repeat
    local ok, why = pose[op](pose)
    if ok then
      r.worked = true
      return true
    end
    if not pose:known() or why == "unknown_pose" or why == "pending_recovery" then
      return fail("unknown_pose")
    elseif why == "save_failed" then
      return fail("save_failed")
    elseif MOVE_DIG[op] == nil then
      return fail("turn_failed")
    end
    local fuel = r.ctx.turtle.getFuelLevel()
    if type(fuel) == "number" and fuel <= 0 then
      return fail("no_fuel")
    end
    local dir, dug = MOVE_DIG[op], false
    if opts.allowDig and dir and digs < MAX_DIGS and r.ctx.turtle[DIRS[dir].inspect]() then
      local f
      dug, f = M.dig(r, { k = "dig", dir = dir })
      if not dug and f.reason ~= "nothing_to_dig" then
        return false, f -- protected_block, inventory_full, ...
      end
      digs = digs + (dug and 1 or 0)
    end
    if not dug then
      if waits >= r.cfg.patternRetries then
        break
      end
      waits = waits + 1
      r.sleep(r.cfg.patternWait)
    end
  until false
  return fail(opts.blocked or "pattern_blocked")
end

-- refuel without a place: from the turtle inventory (with a place, route_job travels first).
function M.refuel(r, s)
  return M.refuelTo(r, s.min, s.place ~= nil)
end

return M
