-- ranch.journal: the one saved snapshot (/ranch.dat) behind the ranch worker: pose journal, phase and pass
-- cursor, one unresolved world action at most, due times and the last result. It owns the single latch
-- for save failures: once a save fails (a false return or a thrown error other than CC's termination),
-- every world mutation is refused and nothing more is written until a restart.
--
-- Snapshot = { version = 1, locked, fingerprint, known, pose?, pending?, post, phase, paused,
--   nextProductMs?, nextBreedMs?, weakNextMs?, lastResult?, pass?, action?, herdHold?, productHold?, productMisses?,
--   productLast?, reanchored? }
--   locked = the Config the module was locked to; fingerprint = route.fingerprint of it.
--   known/pose/pending = the turtle_lib pose journal state (dock frame; only aisle poses; pending is a
--     forward or turn whose outcome is not decided). `post` is derived from the committed pose and saved
--     in the same write; the pose and `action` are mutually exclusive intents (a pending pose has no action).
--   phase = "dock" | "outbound" | "work" | "returning" | "delivering": dock and delivering are at post 0,
--     work at a post (post 0 only for a module with no posts), unless the pose is unknown, pending or
--     `reanchored`.
--   weakNextMs = the first time (UTC milliseconds) a Weak core pickup may be called again (ranch.cores), saved in the same
--     write as the intent of a call, then extended from its completion.
--   pass = { post, kind?, pair?, jobs?, nextJob?, pickup?, farthestPost?, cancelled? }, a cursor on the route's posts;
--       cancelled (a product pass only) = true once a dock re-anchor (confirmPose) cancelled the visits not yet performed,
--       saved in the same write as the confirmation and kept until the pass is cleared; farthestPost
--       (ranch.service) = the farthest post the pass goes to (0..stations): the greatest job station of a product pass, the
--       last breeder post (stations) of a breed pass, saved with the pass so a resumed one funds the same route; pickup = { station, calls } (a
--       product pass only): the Weak pickup calls spent at one post for the visit (1 .. MAX_PICKUP_CALLS; a stopping
--       outcome, such as a full pack or nothing to take, saves the maximum), kept in the pass until its next post asks;
--       kind = "product" (ranch.products)
--       carries jobs = ProductJob[] (1 to MAX_PRODUCT_JOBS, each { kind = the locked product, station }: station 0 for
--       eggs, 1..stations for milk and wool, no duplicate) and nextJob = the job the pass is at (1 .. #jobs + 1; past the
--       last one the pass is done); a product action is the job at nextJob and settling it moves the cursor one on;
--       kind = "breed" (ranch.breed) carries the pair:
--       pair = { stage = "unspent" | "a_committed" | "ended", startedMs?, a?, b?, cause? }, cause = the code of the
--       refusal that ended the pair without a call = { kind = "wait" | "blocked" | "error", code, detail? } (detail:
--       station, side, itemId, expectedId, amount only), a, b = FeedOutcome =
--       { station, spent, accepted, uncertain } (spent = feed items the call took, accepted implies spent 1 and not
--       uncertain). unspent: the A intent is saved (action feed at station 1, startedMs); a_committed: A was accepted
--       (a, startedMs), no action yet or the B intent (action feed at station 2); ended: nothing more is fed (a, b?).
--   herdHold = { faces = Station[] (ascending), reason = "feed_spent" | "feed_uncertain" }: the breeder faces a feed
--       was spent or left uncertain at, until a local check clears them; independent of the pass. A feed action
--       always has one (its provisional hold), and the hold covers both faces while a pair is unspent or a_committed.
--   action = { kind, station, ... }: station 0..stations;
--     the turtle is at that post (or `reanchored`, then at the verified dock). Further fields of kind are
--     defined by the tasks that write them. The only kind validated here is the dock's (ranch.depot):
--       { kind = "dock", station = 0, op = "deliver" | "feed_top_up" | "refuel" | "split_bucket", slot,
--         targetSlot? (split_bucket only: the empty slot that receives the bucket), id, nbt?, limit (the most
--         units the operation may move), before = Scan, fuelBefore? (refuel only: the level before the burn),
--         receiverBefore? (deliver only: the units of that item the receiver held before, so a restart can confirm the
--         receipt),
--         unconfirmed? (deliver only, true: units left the turtle and the receiver did not show them; latched until
--         a local operator clears the intent) }
--     and the feed intent of ranch.breed:
--       { kind = "feed", station = 1 | 2, slot, before = Scan, startedMs }: slot holds the species' plain feed item in the
--       baseline (outside the fuel slot); the call is one turtle.place() at the work face.
--     and the product intent of ranch.products:
--       { kind = "product", station = 1..stations, job = ProductJob (milk or wool at that station), slot, before = Scan }:
--       slot holds, in the baseline, the one supply of the job outside the fuel slot (a single plain Empty Bucket, or one
--       Shears, count 1); the pass is a product pass at nextJob = that job with post = station; the call is one
--       turtle.place() at the work face.
--     and the Weak core pickup intent of ranch.cores:
--       { kind = "pickup", station = 1..stations, side = "left" | "right", slot, before = Scan }: slot is an empty slot in the
--       baseline (outside the fuel slot) that receives the pickup, the pass is a product pass at that post (pass.post and
--       pass.pickup.station are the station) and the locked setup has corePickup; the call is one core collectItems().
--       Scan = { size, free, slots = { [slot] = { name, count, nbt?, maxCount?, space?, damage?, maxDamage? } } }, the inventory
--       before the call, so a restart can tell from the live slot deltas what the call did.
--   productHold = { { station, code }, ... }: every work post (1..stations, ascending; a post once per code, ascending
--       by code, when it was held for two reasons) whose product job
--       saw an unexpected inventory change, an unexplained change of the tool, an unusable fixture answer or too many
--       misses in a row (code "unexpected_change" | "water_bucket" | "fixture_fault" | "repeated_miss" |
--       "tool_uncertain"); each stays off until a local review clears them; independent of the pass and the herd hold.
--   productMisses = { { station, count }, ... }: the misses in a row of the posts that have some (count 1..one less
--       than PRODUCT_MISS_LIMIT; the limit itself is a hold), so a restart does not forget them.
--   productLast = ProductOutcome: the outcome of the last product job settled (see ranch.products), saved in the
--       commit that consumed the job.
--   inputHold = { slots = integer[] }: slots (ascending) that received something unexpected at a dock
--     transfer; the dock holds those items aboard until a local Recover verified them emptied.
--   lastResult = { kind, code?, detail? } (ranch Result). reanchored = true only with an action: the live
--     pose was re-anchored at the verified dock while the intent stayed at its original station; only
--     confirmPose sets it (a patch may only clear it).
--   localConfirm = true while a pending move or turn is ambiguous: only a local confirmation (confirmPose)
--     settles it, whatever the evidence says on a later start. Set and cleared by the journal only.
-- Navigation never moves while an action is outstanding, and a move or confirmation that would commit a phase
-- the new pose cannot have is refused (nav) or has its phase derived (confirmPose).
-- Only `version` is persisted (pose.sanitize is given the same number as `v`). Unknown keys are refused:
-- a task that adds a field adds it to FIELDS below.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local state = require("turtle_lib.state")
local stream = require("turtle_lib.state_stream")
local config = require("ranch.config")
local route = require("ranch.route")
local species = require("ranch.species")

local copy, isInt, samePose = util.copy, util.isInt, util.samePose

local M = {}

M.PATH = "/ranch.dat"
M.VERSION = 1
M.CLEAR = setmetatable({}, { __tostring = function() return "journal.CLEAR" end })
M.PHASES = { dock = true, outbound = true, work = true, returning = true, delivering = true }

local FIELDS = {
  version = true, locked = true, fingerprint = true, known = true, pose = true, pending = true, post = true,
  phase = true, paused = true, nextProductMs = true, nextBreedMs = true, weakNextMs = true, lastResult = true, pass = true,
  action = true, herdHold = true, reanchored = true, localConfirm = true, inputHold = true, productHold = true,
  productMisses = true, productLast = true,
}
-- a patch never writes these: the pose journal and the lock own them
local OWNED = {
  version = true, locked = true, fingerprint = true, known = true, pose = true, pending = true, post = true,
  localConfirm = true,
}
local PENDING_OPS = { forward = true, turnLeft = true, turnRight = true }


local MAX_COUNT = 1000
M.MAX_COUNT = MAX_COUNT
M.MAX_RECEIVER_COUNT = 100000 -- the most units of one item a receiver can hold (54 slots of 64 and more)
M.MAX_FEED = 2 -- a top-up is the two-feed requirement at most
M.MAX_SLOTS = 16
M.FUEL_SLOT = 16
M.DOCK_OPS = { deliver = true, feed_top_up = true, refuel = true, split_bucket = true }
local ITEM_KEYS = { name = true, count = true, nbt = true, maxCount = true, space = true, damage = true, maxDamage = true }
M.MAX_DURABILITY = 100000
M.PRODUCT_KINDS = { milk = true, wool = true, eggs = true }
M.MAX_PRODUCT_JOBS = 4
M.PRODUCT_HOLD_CODES = { unexpected_change = true, water_bucket = true, fixture_fault = true, repeated_miss = true,
  tool_uncertain = true, pickup_unexpected = true }
M.PRODUCT_HOLD_CODE_COUNT = 6 -- the codes above: a post can hold once per code, never more
M.MAX_PICKUP_CALLS = 2 -- Weak pickup calls per post visit
M.PICKUP_SIDES = { left = true, right = true }
M.PRODUCT_MISS_LIMIT = 3
M.PRODUCT_OUTCOME_CODES = { milked = true, sheared = true, shear_uncertain = true, tool_broke = true, miss = true, unspent = true, held = true,
  checked = true, full = true }
local OUTCOME_FIELDS = { job = true, code = true, cargoGained = true, toolChanged = true, uncertain = true }
local PRODUCT_KEYS = { kind = true, station = true, job = true, slot = true, before = true }
local PICKUP_KEYS = { kind = true, station = true, side = true, slot = true, before = true }
M.PAIR_STAGES = { unspent = true, a_committed = true, ended = true }
M.HOLD_REASONS = { feed_spent = true, feed_uncertain = true }
local FEED_KEYS = { kind = true, station = true, slot = true, before = true, startedMs = true }
local PAIR_KEYS = { stage = true, startedMs = true, a = true, b = true, cause = true }
local OUTCOME_KEYS = { station = true, spent = true, accepted = true, uncertain = true }
local ACTION_KEYS = {
  kind = true, station = true, op = true, slot = true, targetSlot = true, id = true, nbt = true, limit = true,
  before = true, fuelBefore = true, receiverBefore = true, unconfirmed = true,
}

local function whole(v, lo, hi)
  return isInt(v) and v >= lo and v <= hi
end

-- A saved inventory scan: slot-indexed items inside the turtle's slots, nothing unknown.
local function validScan(scan)
  if type(scan) ~= "table" then return false end
  for key in pairs(scan) do
    if key ~= "size" and key ~= "free" and key ~= "slots" then return false end
  end
  if not whole(scan.size, 1, M.MAX_SLOTS) or not whole(scan.free, 0, scan.size) or type(scan.slots) ~= "table" then return false end
  local occupied = 0
  for slot, item in pairs(scan.slots) do
    if not whole(slot, 1, scan.size) or type(item) ~= "table" then return false end
    for key in pairs(item) do
      if not ITEM_KEYS[key] then return false end
    end
    if not config.validId(item.name) or not whole(item.count, 1, MAX_COUNT)
      or (item.nbt ~= nil and (type(item.nbt) ~= "string" or #item.nbt > 200))
      or (item.maxCount ~= nil and not whole(item.maxCount, 1, MAX_COUNT))
      or (item.space ~= nil and not whole(item.space, 0, MAX_COUNT))
      or (item.damage ~= nil and not whole(item.damage, 0, M.MAX_DURABILITY))
      or (item.maxDamage ~= nil and not whole(item.maxDamage, 0, M.MAX_DURABILITY))
      or (item.damage ~= nil and item.maxDamage ~= nil and item.damage > item.maxDamage) then
      return false
    end
    occupied = occupied + 1
  end
  return occupied + scan.free <= scan.size
end
M.validScan = validScan

local function sameItem(item, id, nbt)
  return item ~= nil and item.name == id and item.nbt == nbt
end

-- nil when the dock action is well formed, else why. Pose rules are the general ones; this is the shape and
-- its consistency with the saved inventory.
local function dockActionFault(action)
  for key in pairs(action) do
    if not ACTION_KEYS[key] then return "dock action field " .. tostring(key) end
  end
  if action.station ~= 0 then return "dock action is at the dock" end
  if not M.DOCK_OPS[action.op] then return "dock action op" end
  if not validScan(action.before) then return "dock action inventory" end
  local before = action.before
  -- every slot of the baseline is known (an item or proven empty): a slot nobody read cannot be judged later
  local occupied = 0
  for _ in pairs(before.slots) do occupied = occupied + 1 end
  if occupied + before.free ~= before.size then return "dock action baseline has an unread slot" end
  if not whole(action.slot, 1, before.size) then return "dock action slot" end
  if not config.validId(action.id) or (action.nbt ~= nil and (type(action.nbt) ~= "string" or #action.nbt > 200)) then
    return "dock action item"
  end
  if not whole(action.limit, 1, MAX_COUNT) then return "dock action limit" end
  local op, held = action.op, before.slots[action.slot]
  if op ~= "split_bucket" and action.targetSlot ~= nil then return "dock action target slot" end
  if op ~= "refuel" and action.fuelBefore ~= nil then return "dock action fuel" end
  if action.unconfirmed ~= nil and (op ~= "deliver" or action.unconfirmed ~= true) then return "dock action unconfirmed" end
  if action.receiverBefore ~= nil and (op ~= "deliver" or not whole(action.receiverBefore, 0, M.MAX_RECEIVER_COUNT)) then
    return "dock action receiver count"
  end
  if op == "deliver" then
    if action.slot == M.FUEL_SLOT or not sameItem(held, action.id, action.nbt) or action.limit > held.count then
      return "dock delivery does not match its slot"
    end
  elseif op == "feed_top_up" then
    if action.limit > M.MAX_FEED or action.slot == M.FUEL_SLOT or (held ~= nil and not sameItem(held, action.id, action.nbt)) then
      return "dock top-up does not match its slot"
    end
  elseif op == "refuel" then
    local fuel = action.fuelBefore
    if action.slot ~= M.FUEL_SLOT or not sameItem(held, action.id, action.nbt) or action.limit > held.count
      or not (whole(fuel, 0, config.SAFE) or fuel == "unlimited") then
      return "dock refuel does not match the fuel slot"
    end
  else
    local target = action.targetSlot
    if not whole(target, 1, before.size) or target == action.slot or target == M.FUEL_SLOT
      or action.slot == M.FUEL_SLOT or not sameItem(held, action.id, action.nbt) or action.limit >= held.count
      or before.slots[target] ~= nil then
      return "dock split does not match its slots"
    end
  end
end

-- nil when the outcome is a well formed FeedOutcome of `station`, else why.
local function outcomeFault(outcome, station)
  if type(outcome) ~= "table" then return "feed outcome" end
  for key in pairs(outcome) do
    if not OUTCOME_KEYS[key] then return "feed outcome field " .. tostring(key) end
  end
  if outcome.station ~= station or not whole(outcome.spent, 0, MAX_COUNT) or type(outcome.accepted) ~= "boolean"
    or type(outcome.uncertain) ~= "boolean" then
    return "feed outcome"
  end
  if outcome.accepted and (outcome.spent ~= 1 or outcome.uncertain) then return "feed outcome accepted without one clean debit" end
end

local function inTime(v)
  return isInt(v) and v >= 0 and v <= config.SAFE
end

-- nil when the pair is well formed, else why (its consistency with the action is checked by feedActionFault's callers).
local function pairFault(pair)
  if type(pair) ~= "table" then return "pair" end
  for key in pairs(pair) do
    if not PAIR_KEYS[key] then return "pair field " .. tostring(key) end
  end
  if type(pair.stage) ~= "string" or not M.PAIR_STAGES[pair.stage] then return "pair stage" end
  if pair.startedMs ~= nil and not inTime(pair.startedMs) then return "pair startedMs" end
  if pair.cause ~= nil then
    local cause = pair.cause
    if type(cause) ~= "table" then return "pair cause" end
    for key in pairs(cause) do
      if key ~= "kind" and key ~= "code" and key ~= "detail" then return "pair cause field " .. tostring(key) end
    end
    if (cause.kind ~= "wait" and cause.kind ~= "blocked" and cause.kind ~= "error") or type(cause.code) ~= "string"
      or cause.code == "" or #cause.code > 40 then
      return "pair cause"
    end
    if cause.detail ~= nil then
      if type(cause.detail) ~= "table" then return "pair cause detail" end
      for key, value in pairs(cause.detail) do
        local good = (key == "station" and whole(value, 0, 2)) or (key == "amount" and whole(value, 0, config.SAFE))
          or ((key == "side" or key == "itemId" or key == "expectedId") and type(value) == "string" and #value <= 100)
        if not good then return "pair cause detail " .. tostring(key) end
      end
    end
  end
  if pair.a ~= nil then
    local fault = outcomeFault(pair.a, 1)
    if fault then return fault end
  end
  if pair.b ~= nil then
    local fault = outcomeFault(pair.b, 2)
    if fault then return fault end
  end
  local stage = pair.stage
  if stage == "unspent" and (pair.a ~= nil or pair.b ~= nil or pair.startedMs == nil) then return "pair unspent" end
  if stage == "a_committed" and (pair.a == nil or not pair.a.accepted or pair.b ~= nil or pair.startedMs == nil) then
    return "pair a_committed"
  end
  if stage == "ended" and pair.a == nil then return "pair ended without an A outcome" end
  if pair.b ~= nil and not (pair.a and pair.a.accepted) then return "pair B without an accepted A" end
end

local function herdHoldFault(hold, stations)
  if type(hold) ~= "table" then return "herdHold" end
  for key in pairs(hold) do
    if key ~= "faces" and key ~= "reason" then return "herdHold field " .. tostring(key) end
  end
  if type(hold.reason) ~= "string" or not M.HOLD_REASONS[hold.reason] then return "herdHold reason" end
  local faces = hold.faces
  if type(faces) ~= "table" or #faces == 0 then return "herdHold faces" end
  local last = 0
  for key, face in pairs(faces) do
    if not whole(key, 1, #faces) or not whole(face, 1, stations) then return "herdHold faces" end
  end
  for i = 1, #faces do
    if faces[i] == nil or faces[i] <= last then return "herdHold faces" end
    last = faces[i]
  end
end

-- nil when the feed intent is well formed, else why: one turtle.place() with the species' plain feed from a slot
-- outside the fuel slot, at a breeder face of a two-post module.
local function feedActionFault(action, feedId, stations)
  for key in pairs(action) do
    if not FEED_KEYS[key] then return "feed action field " .. tostring(key) end
  end
  if stations ~= 2 or (action.station ~= 1 and action.station ~= 2) then return "feed action station" end
  if not validScan(action.before) then return "feed action inventory" end
  local before = action.before
  local occupied = 0
  for _ in pairs(before.slots) do occupied = occupied + 1 end
  if occupied + before.free ~= before.size then return "feed action baseline has an unread slot" end
  if not whole(action.slot, 1, before.size) or action.slot == M.FUEL_SLOT then return "feed action slot" end
  local held = before.slots[action.slot]
  if not sameItem(held, feedId, nil) then return "feed action does not match its slot" end
  if not inTime(action.startedMs) then return "feed action startedMs" end
end

-- nil when `job` is a well formed ProductJob of the locked setup, else why.
local function jobFault(job, setup)
  if type(job) ~= "table" then return "product job" end
  for key in pairs(job) do
    if key ~= "kind" and key ~= "station" then return "product job field " .. tostring(key) end
  end
  if type(job.kind) ~= "string" or not M.PRODUCT_KINDS[job.kind] or job.kind ~= setup.products then return "product job kind" end
  if job.kind == "eggs" then
    if job.station ~= 0 then return "product job eggs station" end
  elseif not whole(job.station, 1, setup.stations) then
    return "product job station"
  end
end

-- nil when the pass of kind "product" is well formed, else why.
local function productPassFault(pass, setup)
  local jobs = pass.jobs
  if type(jobs) ~= "table" then return "product jobs" end
  local n = 0
  for key in pairs(jobs) do
    if not whole(key, 1, M.MAX_PRODUCT_JOBS) then return "product jobs" end
    n = n + 1
  end
  if n == 0 then return "product jobs" end
  local seen = {}
  for i = 1, n do
    local fault = jobFault(jobs[i], setup)
    if fault then return fault end
    local id = jobs[i].kind .. ":" .. jobs[i].station
    if seen[id] then return "product jobs repeat" end
    seen[id] = true
  end
  if not whole(pass.nextJob, 1, n + 1) then return "product cursor" end
end

-- nil when `list` is an array of 1.. entries with a station (1..stations, strictly ascending; with `byField`, strictly
-- ascending by (station, field) so a station may appear once per value) and one more field `field` that `valid(value)`
-- accepts, else why.
local function stationList(list, stations, name, field, valid, byField, maxEntries)
  if type(list) ~= "table" then return name end
  local n = 0
  for key in pairs(list) do
    if not whole(key, 1, maxEntries or stations) then return name end
    n = n + 1
  end
  if n == 0 then return name end
  local last, lastValue = 0, nil
  for i = 1, n do
    local entry = list[i]
    if type(entry) ~= "table" then return name .. " entry" end
    for key in pairs(entry) do
      if key ~= "station" and key ~= field then return name .. " field " .. tostring(key) end
    end
    if not whole(entry.station, 1, stations) then return name .. " station" end
    if not valid(entry[field]) then return name .. " " .. field end
    local after = entry.station > last or (byField and entry.station == last and entry[field] > lastValue)
    if not after then return name .. " order" end
    last, lastValue = entry.station, entry[field]
  end
end

local function productHoldFault(hold, stations)
  return stationList(hold, stations, "productHold", "code", function(code)
    return type(code) == "string" and M.PRODUCT_HOLD_CODES[code] == true
  end, true, stations * M.PRODUCT_HOLD_CODE_COUNT)
end

local function productMissesFault(misses, stations)
  return stationList(misses, stations, "productMisses", "count", function(count)
    return whole(count, 1, M.PRODUCT_MISS_LIMIT - 1)
  end)
end

-- nil when `last` is a well formed ProductOutcome of the locked setup, else why.
local function productLastFault(last, setup)
  if type(last) ~= "table" then return "productLast" end
  for key in pairs(last) do
    if not OUTCOME_FIELDS[key] then return "productLast field " .. tostring(key) end
  end
  local fault = jobFault(last.job, setup)
  if fault then return "productLast " .. fault end
  if type(last.code) ~= "string" or not M.PRODUCT_OUTCOME_CODES[last.code] then return "productLast code" end
  if not whole(last.cargoGained, 0, MAX_COUNT) then return "productLast cargoGained" end
  if type(last.uncertain) ~= "boolean" then return "productLast uncertain" end
  if last.toolChanged ~= nil and type(last.toolChanged) ~= "boolean" then return "productLast toolChanged" end
end

-- nil when the product intent is well formed, else why: one turtle.place() with the job's one supply, at the post the
-- pass cursor is at.
local function productActionFault(action, pass, setup)
  for key in pairs(action) do
    if not PRODUCT_KEYS[key] then return "product action field " .. tostring(key) end
  end
  local fault = jobFault(action.job, setup)
  if fault then return fault end
  if action.job.kind == "eggs" then return "an eggs job has no world action" end
  if action.station ~= action.job.station then return "product action station" end
  if not validScan(action.before) then return "product action inventory" end
  local before = action.before
  local occupied = 0
  for _ in pairs(before.slots) do occupied = occupied + 1 end
  if occupied + before.free ~= before.size then return "product action baseline has an unread slot" end
  if action.slot == M.FUEL_SLOT then return "product action slot" end
  local held, sp = before.slots[action.slot], species.get(setup.species)
  if sp == nil or held == nil or held.name ~= sp.supplyId or held.count ~= 1
    or (action.job.kind == "milk" and held.nbt ~= nil) then
    return "product action does not match its slot"
  end
  local at = pass and pass.kind == "product" and type(pass.jobs) == "table" and pass.jobs[pass.nextJob] or nil
  if pass == nil or pass.post ~= action.station or type(at) ~= "table" or at.kind ~= action.job.kind
    or at.station ~= action.job.station then
    return "product action does not match its pass cursor"
  end
end

-- nil when `pickup` is a well formed pass.pickup of the locked setup, else why.
local function passPickupFault(pickup, stations)
  if type(pickup) ~= "table" then return "pass pickup" end
  for key in pairs(pickup) do
    if key ~= "station" and key ~= "calls" then return "pass pickup field " .. tostring(key) end
  end
  if not whole(pickup.station, 1, stations) or not whole(pickup.calls, 1, M.MAX_PICKUP_CALLS) then return "pass pickup" end
end

-- nil when the Weak pickup intent is well formed, else why: one core collectItems() into an empty slot outside the fuel slot,
-- at the post the product pass is at.
local function pickupActionFault(action, pass, snap)
  for key in pairs(action) do
    if not PICKUP_KEYS[key] then return "pickup action field " .. tostring(key) end
  end
  if snap.locked.corePickup ~= true then return "pickup action without corePickup" end
  -- the writer saves the intent, the attempt and the cooldown in one write: an intent without its cooldown is not ours
  if snap.weakNextMs == nil then return "pickup action without its saved cooldown" end
  if not whole(action.station, 1, MAX_COUNT) then return "pickup action station" end
  if type(action.side) ~= "string" or not M.PICKUP_SIDES[action.side] then return "pickup action side" end
  if not validScan(action.before) then return "pickup action inventory" end
  local before = action.before
  local occupied = 0
  for _ in pairs(before.slots) do occupied = occupied + 1 end
  if occupied + before.free ~= before.size then return "pickup action baseline has an unread slot" end
  if not whole(action.slot, 1, before.size) or action.slot == M.FUEL_SLOT then return "pickup action slot" end
  if before.slots[action.slot] ~= nil then return "pickup action slot is not empty in the baseline" end
  if pass == nil or pass.kind ~= "product" or pass.post ~= action.station or type(pass.pickup) ~= "table"
    or pass.pickup.station ~= action.station then
    return "pickup action does not match its pass cursor"
  end
end

local function inputHoldFault(hold)
  if type(hold) ~= "table" then return "inputHold" end
  for key in pairs(hold) do
    if key ~= "slots" then return "inputHold field " .. tostring(key) end
  end
  local slots = hold.slots
  if type(slots) ~= "table" or #slots == 0 then return "inputHold slots" end
  local last = 0
  for key, slot in pairs(slots) do
    if not whole(key, 1, #slots) or not whole(slot, 1, M.MAX_SLOTS) then return "inputHold slots" end
  end
  for i = 1, #slots do
    if slots[i] == nil or slots[i] <= last then return "inputHold slots" end
    last = slots[i]
  end
end

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

-- Calls a fixture callback, passing CC's termination through. nil when it throws anything else (or returns
-- nothing): a callback that cannot answer is never evidence.
local function ask(f, ...)
  if type(f) ~= "function" then return nil end
  local ok, value = pcall(f, ...)
  if not ok then
    if value == stream.TERMINATED then error(value, 0) end
    return nil
  end
  return value
end
M.ask = ask

local function deepEqual(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not deepEqual(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- `list` (a saved productHold, or nil) plus an entry for each of `codes` the station is not held for yet, ascending by
-- (station, code): the one place that builds the list the validator accepts.
function M.withHolds(list, station, codes)
  local out = {}
  for _, e in ipairs(list or {}) do out[#out + 1] = copy(e) end
  for _, code in ipairs(codes) do
    local present = false
    for _, e in ipairs(out) do
      if e.station == station and e.code == code then present = true end
    end
    if not present then out[#out + 1] = { station = station, code = code } end
  end
  table.sort(out, function(a, b)
    if a.station ~= b.station then return a.station < b.station end
    return a.code < b.code
  end)
  return out
end

-- The aisle post (0..stations) of a dock-frame pose, nil off the aisle.
function M.postOf(p, stations)
  if type(p) ~= "table" or p.x ~= 0 or p.y ~= 0 or not isInt(p.z) or p.z > 0 or 0 - p.z > stations then return nil end
  return 0 - p.z
end

local function onAisle(p, stations)
  return pose.validPose(p) and M.postOf(p, stations) ~= nil
end

local function derivePhase(snap, post)
  if post == 0 then return "dock" end
  if snap.action and snap.action.station == post then return "work" end
  return "returning"
end

local function stationsOf(ctx)
  return ctx.route.setup.stations
end

-- code, why, conflict for a snapshot that does not hold, nil when it does. ctx = { route, fixture }.
-- conflict = "pending" for a fault in the pending entry itself; "phase_pose" only for the last rule (a recognized phase the settled pose cannot have): every
-- other field was valid by then, so it is the one fault a phase can be derived for.
local function check(snap, ctx)
  if type(snap) ~= "table" then return "state_invalid", "not a table" end
  if not isInt(snap.version) then return "state_invalid", "version" end
  if snap.version > M.VERSION then return "state_future", "version " .. snap.version end
  if snap.version ~= M.VERSION then return "state_invalid", "version " .. snap.version end
  for key in pairs(snap) do
    if not FIELDS[key] then return "state_invalid", "unknown field " .. tostring(key) end
  end
  if type(snap.fingerprint) ~= "string" then return "state_invalid", "fingerprint" end
  if snap.fingerprint ~= ctx.route.fingerprint then return "state_fingerprint", "another setup" end
  if not ctx.lockChecked then
    -- the saved lock must already be the normalized config: a missing field is not defaulted
    local locked = config.validate(snap.locked, function(key) if key == ctx.fixture.key then return ctx.fixture end end)
    if not locked or not deepEqual(locked, snap.locked) then return "state_invalid", "locked setup" end
    local lockedRoute = route.compile(locked, ctx.fixture)
    if not lockedRoute or lockedRoute.fingerprint ~= snap.fingerprint then return "state_invalid", "locked setup" end
  end
  local stations = stationsOf(ctx)

  if type(snap.known) ~= "boolean" then return "state_invalid", "known" end
  local probe = copy(snap)
  probe.v = snap.version
  local clean = pose.sanitize(probe, M.VERSION)
  if not clean or clean.known ~= snap.known then
    return "state_invalid", "pose", snap.pending ~= nil and "pending" or nil
  end
  if not snap.known then
    if snap.pose ~= nil or snap.pending ~= nil or snap.post ~= nil then return "state_invalid", "pose of an unknown pose" end
  else
    if not onAisle(snap.pose, stations) then return "state_invalid", "pose off the aisle" end
    if snap.post ~= M.postOf(snap.pose, stations) then return "state_cursor", "post is not the committed pose's" end
    local pending = snap.pending
    if pending ~= nil then
      if type(pending) ~= "table" or not PENDING_OPS[pending.op] then return "state_invalid", "pending op", "pending" end
      for key in pairs(pending) do
        if key ~= "op" and key ~= "from" and key ~= "fuelBefore" then return "state_invalid", "pending field " .. tostring(key), "pending" end
      end
      if not samePose(pending.from, snap.pose) then return "state_invalid", "pending does not start at the pose", "pending" end
      if pending.op == "forward" then
        if not onAisle(pose.nextPose(pending.from, "forward"), stations) then return "state_invalid", "pending move ends off the aisle", "pending" end
        if not ((isInt(pending.fuelBefore) and pending.fuelBefore >= 0) or pending.fuelBefore == "unlimited") then
          return "state_invalid", "pending fuel", "pending"
        end
      elseif pending.fuelBefore ~= nil then
        return "state_invalid", "pending turn fuel", "pending"
      end
    end
  end

  if type(snap.paused) ~= "boolean" then return "state_invalid", "paused" end
  if snap.nextProductMs ~= nil and not inTime(snap.nextProductMs) then return "state_invalid", "nextProductMs" end
  if snap.nextBreedMs ~= nil and not inTime(snap.nextBreedMs) then return "state_invalid", "nextBreedMs" end
  if snap.weakNextMs ~= nil and not inTime(snap.weakNextMs) then return "state_invalid", "weakNextMs" end
  local last = snap.lastResult
  if last ~= nil then
    if type(last) ~= "table" or (last.kind ~= "ok" and last.kind ~= "wait" and last.kind ~= "blocked" and last.kind ~= "error")
      or (last.code ~= nil and type(last.code) ~= "string") or (last.detail ~= nil and type(last.detail) ~= "table") then
      return "state_invalid", "lastResult"
    end
  end
  if snap.herdHold ~= nil then
    local fault = herdHoldFault(snap.herdHold, stations)
    if fault then return "state_invalid", fault end
  end
  if snap.productHold ~= nil then
    local fault = productHoldFault(snap.productHold, stations)
    if fault then return "state_invalid", fault end
  end
  if snap.productMisses ~= nil then
    local fault = productMissesFault(snap.productMisses, stations)
    if fault then return "state_invalid", fault end
  end
  if snap.productLast ~= nil then
    local fault = productLastFault(snap.productLast, ctx.route.setup)
    if fault then return "state_invalid", fault end
  end

  if type(snap.phase) ~= "string" or not M.PHASES[snap.phase] then return "state_cursor", "phase" end
  local at = snap.known and snap.post or nil
  local pass = snap.pass
  if pass ~= nil then
    if type(pass) ~= "table" or not isInt(pass.post) or pass.post < 0 or pass.post > stations then return "state_cursor", "pass" end
    for key in pairs(pass) do
      if key ~= "post" and key ~= "kind" and key ~= "pair" and key ~= "jobs" and key ~= "nextJob" and key ~= "pickup"
        and key ~= "farthestPost" and key ~= "cancelled" then
        return "state_cursor", "pass field " .. tostring(key)
      end
    end
    if pass.kind ~= nil and pass.kind ~= "breed" and pass.kind ~= "product" then return "state_cursor", "pass kind" end
    if pass.pair ~= nil then
      if pass.kind ~= "breed" then return "state_cursor", "pair outside a breed pass" end
      local fault = pairFault(pass.pair)
      if fault then return "state_cursor", fault end
    end
    if pass.kind == "product" then
      local fault = productPassFault(pass, ctx.route.setup)
      if fault then return "state_cursor", fault end
    elseif pass.jobs ~= nil or pass.nextJob ~= nil then
      return "state_cursor", "jobs outside a product pass"
    end
    if pass.cancelled ~= nil and (pass.cancelled ~= true or pass.kind ~= "product") then
      return "state_cursor", "pass cancelled"
    end
    if pass.farthestPost ~= nil then
      local farthest = pass.farthestPost
      if not whole(farthest, 0, stations) then return "state_cursor", "pass farthestPost" end
      if pass.kind == "product" then
        local most = 0
        for _, job in ipairs(pass.jobs) do
          if job.station > most then most = job.station end
        end
        if farthest ~= most then return "state_cursor", "pass farthestPost is not its jobs'" end
      elseif pass.kind == "breed" and farthest ~= stations then
        return "state_cursor", "pass farthestPost is not the breeder post"
      end
    end
    if pass.pickup ~= nil then
      if pass.kind ~= "product" then return "state_cursor", "pickup outside a product pass" end
      local fault = passPickupFault(pass.pickup, stations)
      if fault then return "state_cursor", fault end
    end
  end
  local action = snap.action
  if action ~= nil then
    if type(action) ~= "table" or type(action.kind) ~= "string" or action.kind == "" or #action.kind > 40
      or not isInt(action.station) or action.station < 0 or action.station > stations then
      return "state_cursor", "action"
    end
    if snap.pending ~= nil then return "state_cursor", "action beside a pending pose" end
    if action.kind == "dock" then
      local fault = dockActionFault(action)
      if fault then return "state_cursor", fault end
    end
    if action.kind == "feed" then
      local fault = feedActionFault(action, ctx.route.setup.feedId, stations)
      if fault then return "state_cursor", fault end
      -- the pair and the hold are saved with the intent; A is an unspent pair, B follows an accepted A
      local pair = pass and pass.pair
      if type(pair) ~= "table" or snap.herdHold == nil then return "state_cursor", "feed action without its pair and hold" end
      if (action.station == 1) ~= (pair.stage == "unspent") or (action.station == 2 and pair.stage ~= "a_committed") then
        return "state_cursor", "feed action does not match the pair stage"
      end
    end
    if action.kind == "product" then
      local fault = productActionFault(action, pass, ctx.route.setup)
      if fault then return "state_cursor", fault end
    end
    if action.kind == "pickup" then
      local fault = pickupActionFault(action, pass, snap)
      if fault then return "state_cursor", fault end
    end
    if at ~= nil and snap.pending == nil and at ~= action.station and not (snap.reanchored == true and at == 0) then
      return "state_cursor", "action is at another post than the pose"
    end
  end
  local feeding = action ~= nil and action.kind == "feed"
  -- an active pair (and so a pending feed) holds both breeder faces: a debit saved without it would lose them
  if pass and pass.pair and (pass.pair.stage == "unspent" or pass.pair.stage == "a_committed") then
    local hold = snap.herdHold
    if hold == nil or #hold.faces ~= 2 or hold.faces[1] ~= 1 or hold.faces[2] ~= 2 then
      return "state_cursor", "an active pair without the hold of both faces"
    end
  end
  if not feeding and pass and pass.pair and pass.pair.stage == "unspent" then
    return "state_cursor", "unspent pair without its feed action"
  end
  if snap.inputHold ~= nil then
    local fault = inputHoldFault(snap.inputHold)
    if fault then return "state_invalid", fault end
  end
  if snap.reanchored ~= nil and (type(snap.reanchored) ~= "boolean" or (snap.reanchored and action == nil)) then
    return "state_cursor", "reanchored"
  end
  if snap.reanchored == true and action.station == 0 then return "state_cursor", "reanchored at the dock's own action" end
  if snap.reanchored == true and at ~= nil and snap.pending == nil and at ~= 0 then
    return "state_cursor", "reanchored away from the dock"
  end
  if snap.localConfirm ~= nil and (snap.localConfirm ~= true or snap.pending == nil) then
    return "state_cursor", "localConfirm"
  end
  if at ~= nil and snap.pending == nil and snap.reanchored ~= true then
    if (snap.phase == "dock" or snap.phase == "delivering") and at ~= 0 then return "state_cursor", "phase " .. snap.phase .. " away from the dock", "phase_pose" end
    if snap.phase == "work" and at == 0 and stations > 0 then return "state_cursor", "phase work at the dock", "phase_pose" end
  end
  return nil
end
M.check = check

-- The pose core with the ranch hooks: it saves the whole snapshot, so pose, post and the other fields
-- always land in one write, and its evidence comes from the fixture's passive observations.
local RanchPose = setmetatable({}, { __index = pose.Pose })
RanchPose.__index = RanchPose

local function latch(j, why)
  j.fault = j.fault or "save_failed"
  j.faultWhy = j.faultWhy or tostring(why)
end

function RanchPose:save()
  local j = self.owner
  -- after the first failure nothing is written again
  if j.fault then return false, "save_failed" end
  local out = copy(self.data)
  out.post = self.data.known and M.postOf(self.data.pose, j.stations) or nil
  -- nothing illegal is ever written. A refused intent (nothing acted yet) is reported; a refused commit
  -- (the world already changed) latches like any failed save.
  local ctx = { route = j.route, fixture = j.fixture, lockChecked = true }
  local bad, why, conflict = check(out, ctx)
  -- a settled pose (a move that happened) whose recognized phase it cannot have gets the phase derived for
  -- it (nav asks first, so only a saved state from elsewhere gets here). Only that exact conflict in an
  -- otherwise valid snapshot: any other fault (malformed action, unknown phase, ...) latches as it is.
  if conflict == "phase_pose" and not self.data.pending and self.data.known then
    out.phase = derivePhase(out, out.post)
    bad, why = check(out, ctx)
    if not bad then self.data.phase = out.phase end
  end
  if bad then
    j.refusal = bad .. ": " .. tostring(why)
    -- only a well-formed new intent is a refusal; a malformed pending entry is a damaged state: latch
    if self.data.pending and conflict ~= "pending" then return false, "save_failed" end
    latch(j, j.refusal)
    return false, j.refusal
  end
  local called, ok, err = pcall(state.save, self.path, out)
  if not called then
    if ok == stream.TERMINATED then error(ok, 0) end
    latch(j, ok)
    return false, tostring(ok)
  end
  if not ok then
    latch(j, err)
    return false, err
  end
  self.data.post = out.post
  return true
end

-- A forward costs exactly one fuel only where the fixture qualified it, and only while nothing else
-- writes fuel: a core pickup spends fuel too, so with one enabled the fuel level proves nothing.
function RanchPose:canUseMoveFuel(pending)
  local j = self.owner
  return j.fixture.moveFuel == true and j.snap.locked.corePickup ~= true and pose.MOVES[pending.op] == true
    and isInt(pending.fuelBefore)
end

-- A forward is decided only where the fixture's overhead marker names exactly one of the two poses.
-- A callback that throws or answers anything but a boolean leaves it undecided.
function RanchPose:moveEvidence(pending, from, to)
  local fixture, turtle = self.owner.fixture, self.deps.turtle
  local atFrom = ask(fixture.observeMarker, copy(from), turtle)
  local atTo = ask(fixture.observeMarker, copy(to), turtle)
  if atFrom == false and atTo == true then return "moved", "marker" end
  if atFrom == true and atTo == false then return "not_moved", "marker" end
  return nil
end

-- A turn is decided only where the overhead marker confirms the post and the fixture's static block
-- proves one of the two facings; its answer must be one of them. Nothing else counts, a throwing
-- callback included.
function RanchPose:turnEvidence(pending)
  local fixture, turtle = self.owner.fixture, self.deps.turtle
  local from = pending.from
  local to = pose.nextPose(from, pending.op)
  if ask(fixture.observeMarker, copy(from), turtle) ~= true then return nil end
  -- the answer is read and checked inside the protected call: anything that is not a plain pose, or whose
  -- fields cannot be read, is no answer
  local proved = ask(function()
    local answer = fixture.recoverMarker(copy(from), copy(to), turtle)
    if type(answer) ~= "table" or not pose.validPose(answer) then return nil end
    return { x = answer.x, y = answer.y, z = answer.z, f = answer.f }
  end)
  if proved == nil then return nil end
  if samePose(proved, to) then return self:settle(to, "turned", "marker") end
  if samePose(proved, from) then return self:settle(from, "not_turned", "marker") end
  return nil
end

local function candidatesOf(pending)
  return { copy(pending.from), pose.nextPose(pending.from, pending.op) }
end

-- Nothing is guessed: the pending entry stays (so the candidates survive a restart), and the need for a
-- local confirmation is saved, so a later start cannot settle it from evidence that came back.
function RanchPose:undecided(kind, pending)
  if not self.data.localConfirm then
    self.data.localConfirm = true
    if not self:save() then
      self.data.localConfirm = nil
      return "unknown", { saveFailed = true }
    end
  end
  return "unknown", { source = "ambiguous", kind = kind, candidates = candidatesOf(pending) }
end

local function wellFormedPending(pending, at)
  if type(pending) ~= "table" or not PENDING_OPS[pending.op] or not pose.validPose(pending.from)
    or not samePose(pending.from, at) then
    return false
  end
  for key in pairs(pending) do
    if key ~= "op" and key ~= "from" and key ~= "fuelBefore" then return false end
  end
  return true
end

-- With the need for a local confirmation saved no evidence is read again.
function RanchPose:recover()
  local pending = self.data.pending
  -- a pending entry that is not a move or turn from a valid pose is damage, not evidence to read
  if pending ~= nil and not wellFormedPending(pending, self.data.pose) then
    return "unknown", { source = "invalid_pending" }
  end
  if pending and self.data.localConfirm then
    self:drain()
    return "unknown", { source = "local_confirm", candidates = candidatesOf(pending) }
  end
  return pose.Pose.recover(self)
end

local Journal = {}
Journal.__index = Journal

local function build(path, cfg, route_, fixture, deps, snap)
  if type(path) ~= "string" or path == "" then return nil, "journal: a state path is required" end
  if type(cfg) ~= "table" then return nil, "journal: config required" end
  if type(route_) ~= "table" or type(route_.fingerprint) ~= "string" or type(route_.setup) ~= "table"
    or not isInt(route_.setup.stations) then
    return nil, "journal: a compiled route is required"
  end
  if type(fixture) ~= "table" or type(deps) ~= "table" or type(deps.turtle) ~= "table" then
    return nil, "journal: fixture and deps.turtle are required"
  end
  local j = setmetatable({ path = path, cfg = cfg, route = route_, fixture = fixture, deps = deps,
    stations = route_.setup.stations, snap = snap }, Journal)
  j.core = pose.new(path, deps, snap, RanchPose)
  j.core.owner = j
  return j
end

-- Candidate order: main; the temp only when main is missing. Anything else wrong is held, nothing is
-- guessed, and no file is touched.
local function readState(path)
  local data, reason = state.readCandidate(path)
  if data then return data end
  if reason ~= "missing" then
    return nil, reason == "unreadable" and "state_unreadable" or "state_invalid"
  end
  data, reason = state.readCandidate(path .. ".tmp")
  if data then return data end
  if reason == "missing" then return nil, "state_missing" end
  return nil, reason == "unreadable" and "state_unreadable" or "state_invalid"
end

-- Opens the saved state: nil, code with code = "state_missing" | "state_unreadable" | "state_invalid" |
-- "state_future" | "state_fingerprint" | "state_cursor" (and a reason). Damaged or newer files are
-- preserved; the worker holds for local recovery.
function M.open(path, cfg, route_, fixture, deps)
  local j, why = build(path, cfg, route_, fixture, deps, nil)
  if not j then return nil, "journal_args", why end
  local data, code = readState(path)
  if not data then return nil, code end
  local bad, detail = check(data, { route = route_, fixture = fixture })
  if bad then return nil, bad, detail end
  -- a newer program's temp beside this main would be overwritten by the next save: hold instead
  local temp = state.readCandidate(path .. ".tmp")
  if type(temp) == "table" and isInt(temp.version) and temp.version > M.VERSION then
    return nil, "state_future", "temp file of version " .. temp.version
  end
  j.snap = data
  j.core = pose.new(path, deps, data, RanchPose)
  j.core.owner = j
  return j
end

-- The saved state with the setup it locked itself to: data, cfg, compiled route, fixture | nil, code, detail. The fixture is
-- the one the lock names (fixtureFor(key)); the lock is checked as strictly as the snapshot (normalized and compiled), so
-- nothing but a snapshot this program wrote can restore a config. "state_fixture" when this build has no evidence for the
-- fixture the lock names (nothing is damaged then).
local function readLocked(path, fixtureFor)
  if type(path) ~= "string" or path == "" or type(fixtureFor) ~= "function" then
    return nil, "journal_args", "a state path and fixtureFor are required"
  end
  local data, code = readState(path)
  if not data then return nil, code end
  if type(data) ~= "table" or not isInt(data.version) then return nil, "state_invalid", "version" end
  if data.version > M.VERSION then return nil, "state_future", "version " .. data.version end
  if data.version ~= M.VERSION then return nil, "state_invalid", "version " .. data.version end
  local locked = data.locked
  if type(locked) ~= "table" or type(locked.fixture) ~= "string" then return nil, "state_invalid", "locked setup" end
  -- a saved fingerprint that is not one is damage, never a fixture change
  if type(data.fingerprint) ~= "string" or data.fingerprint == "" then return nil, "state_invalid", "fingerprint" end
  local fixture = ask(fixtureFor, locked.fixture)
  if type(fixture) ~= "table" then return nil, "state_fixture", "no evidence for " .. locked.fixture end
  local cfg = config.validate(locked, function(key) if key == fixture.key then return fixture end end)
  if not cfg or not deepEqual(cfg, locked) then
    -- The saved fingerprint is the one of the evidence the lock was made under. The lock must be sound by itself (shape and
    -- ranges); then the current evidence decides, whatever the lock claims for the fields the evidence fixes (species, post
    -- count): the saved fingerprint under any reading of them means nothing changed, so a lock the evidence cannot hold is
    -- damage; no reading gives it, so the evidence changed (the gate keeps the journal).
    local norm = config.normalize(locked)
    if norm and deepEqual(norm, locked) then
      local unchanged = route.evidenceUnchanged(norm, fixture, data.fingerprint)
      if unchanged == false then
        return nil, "state_fingerprint", "the fixture evidence no longer allows the saved setup"
      end
    end
    return nil, "state_invalid", "locked setup"
  end
  local compiled = route.compile(cfg, fixture)
  if not compiled then return nil, "state_invalid", "locked setup" end
  -- a lock that holds on this evidence but whose fingerprint is not the saved one: when the saved fingerprint is the
  -- evidence's under another reading of what the lock claims (post count, species), the evidence is unchanged and the lock is
  -- damaged, not a fixture change
  if compiled.fingerprint ~= data.fingerprint and route.evidenceUnchanged(cfg, fixture, data.fingerprint) == true then
    return nil, "state_invalid", "locked setup"
  end
  return data, cfg, compiled, fixture
end

-- Opens the saved state on the setup it locked itself to. nil, code, detail with the codes of open, "state_fixture" (no
-- evidence for the lock's fixture) and "state_fingerprint": the lock is sound but the fixture's evidence no longer compiles to
-- the saved fingerprint (a revision changed); the journal is untouched and adoptFixture is the way on.
function M.openLocked(path, fixtureFor, deps)
  local data, cfg, compiled, fixture = readLocked(path, fixtureFor)
  if not data then return nil, cfg, compiled end
  if compiled.fingerprint ~= data.fingerprint then return nil, "state_fingerprint", "the fixture evidence changed" end
  return M.open(path, cfg, compiled, fixture, deps)
end

-- After a local decision: keeps the saved journal (pose, pass, action, holds, cooldowns) and records the new fixture
-- evidence's fingerprint, but only when the whole snapshot passes the strict check under the new route. nil, code, detail
-- otherwise; nothing is written then.
function M.adoptFixture(path, fixtureFor, deps)
  local data, cfg, compiled, fixture = readLocked(path, fixtureFor)
  if not data then
    if cfg == "state_fingerprint" then return nil, "state_fingerprint", "the new evidence does not allow the saved setup" end
    return nil, cfg, compiled
  end
  if compiled.fingerprint == data.fingerprint then return nil, "state_invalid", "the fixture evidence did not change" end
  local temp = state.readCandidate(path .. ".tmp")
  if type(temp) == "table" and isInt(temp.version) and temp.version > M.VERSION then
    return nil, "state_future", "temp file of version " .. temp.version
  end
  data.fingerprint = compiled.fingerprint
  local bad, detail = check(data, { route = compiled, fixture = fixture })
  if bad then return nil, bad, detail end
  local j, built = build(path, cfg, compiled, fixture, deps, data)
  if not j then return nil, "journal_args", built end
  if not j.core:save() then return nil, "save_failed", j.faultWhy end
  return j
end

-- First setup at the locally confirmed dock: the pose is the dock home. Refuses to replace any state
-- (main or temp). nil, code.
function M.create(path, cfg, route_, fixture, deps)
  local ok, exists = pcall(function() return fs.exists(path) or fs.exists(path .. ".tmp") end)
  if not ok then
    if exists == stream.TERMINATED then error(exists, 0) end
    return nil, "state_unreadable"
  end
  if exists then return nil, "state_exists" end
  local locked, why = config.validate(cfg, function(key) if type(fixture) == "table" and key == fixture.key then return fixture end end)
  if not locked then return nil, "locked_invalid", why end
  local snap = {
    version = M.VERSION, locked = copy(locked), fingerprint = type(route_) == "table" and route_.fingerprint or nil,
    known = true, pose = { x = 0, y = 0, z = 0, f = 0 }, post = 0, phase = "dock", paused = false,
  }
  local j, built = build(path, cfg, route_, fixture, deps, snap)
  if not j then return nil, "journal_args", built end
  local bad, detail = check(snap, { route = route_, fixture = fixture })
  if bad then return nil, bad, detail end
  if not j.core:save() then return nil, "save_failed", j.faultWhy end
  return j
end

function Journal:latched()
  return self.fault ~= nil
end

local function saveFailed(self)
  return result("error", "save_failed", { why = self.faultWhy })
end

-- A deep copy of the snapshot.
function Journal:read()
  return copy(self.snap)
end

-- Lets an earlier, terminated turtle command finish before fuel or landmark evidence is read.
function Journal:drain()
  self.core:drain()
end

local function replace(dst, src)
  for key in pairs(dst) do dst[key] = nil end
  for key, value in pairs(src) do dst[key] = value end
end

-- Applies patch (field = value, journal.CLEAR to remove) and saves the whole snapshot in one write.
-- The pose fields and the lock are not patchable. Nothing changes when the result would not hold or the
-- save fails.
function Journal:commit(patch)
  if self.fault then return saveFailed(self) end
  if type(patch) ~= "table" then return result("error", "bad_patch", { why = "patch must be a table" }) end
  local nextSnap = copy(self.snap)
  for key, value in pairs(patch) do
    if OWNED[key] or (key == "reanchored" and value ~= M.CLEAR) then
      return result("error", "field_owned", { why = tostring(key) })
    end
    if not FIELDS[key] then return result("error", "bad_patch", { why = "unknown field " .. tostring(key) }) end
    if value == M.CLEAR then nextSnap[key] = nil else nextSnap[key] = copy(value) end
  end
  local bad, why = check(nextSnap, { route = self.route, fixture = self.fixture })
  if bad then return result("error", "bad_patch", { why = bad .. ": " .. tostring(why) }) end
  local before = copy(self.snap)
  replace(self.snap, nextSnap)
  local called, saved = pcall(self.core.save, self.core)
  if not called or not saved then
    replace(self.snap, before)
    if not called then error(saved, 0) end
    return saveFailed(self)
  end
  return result("ok")
end

-- Decides an interrupted move or turn from the evidence (after the drain barrier). "ok" codes: ok, moved,
-- not_moved, turned, not_turned. An undecided pose is a blocked "pose_unknown" with the retained candidates
-- (dock frame); only a local confirmation resolves it.
function Journal:recoverPose()
  if self.fault then return saveFailed(self) end
  local verdict, detail = self.core:recover()
  if detail and detail.saveFailed then return saveFailed(self) end
  if verdict == "unknown" and detail and detail.source == "invalid_pending" then
    return result("blocked", "pending_invalid")
  end
  if verdict == "unknown" then
    local candidates = detail and detail.candidates
    return result("blocked", "pose_unknown", candidates and { candidates = candidates } or nil)
  end
  return result("ok", verdict)
end

-- true, or false, why: whether the snapshot stays legal with the turtle settled at `to` (dock frame, no
-- pending entry) and the phase it has now. Navigation asks before it moves.
function Journal:legal(to)
  local nextSnap = copy(self.snap)
  nextSnap.known, nextSnap.pose, nextSnap.pending, nextSnap.localConfirm = true, copy(to), nil, nil
  nextSnap.post = M.postOf(to, self.stations)
  local bad, why = check(nextSnap, { route = self.route, fixture = self.fixture, lockChecked = true })
  if bad then return false, bad .. ": " .. tostring(why) end
  return true
end

-- A locally confirmed pose (the operator's F3 reading in the dock frame). The turtle's command queue is drained
-- first. A pending move or turn is settled only after recoverPose saved that its evidence was ambiguous, and
-- only to one of its two candidates. With `reanchor` the turtle was set at the marked dock by hand: the
-- overhead marker must show it, and a recorded animal intent stays at its station (reanchored = true).
-- Without reanchor an action pins the pose to its station. The phase is derived when the old one is not
-- legal for the confirmed pose.
function Journal:confirmPose(actual, reanchor)
  if self.fault then return saveFailed(self) end
  if reanchor ~= nil and type(reanchor) ~= "boolean" then return result("error", "bad_args", { why = "reanchor" }) end
  if not onAisle(actual, self.stations) then return result("error", "bad_pose") end
  local snap = self.snap
  local post = M.postOf(actual, self.stations)
  self:drain()
  -- an unsettled move or turn is recovered first (that drains, then either decides or saves the need for
  -- this confirmation); a re-anchor does not skip that
  if snap.pending and not snap.localConfirm then return result("blocked", "recover_first") end
  if reanchor then
    -- only the verified canonical dock: its post, facing 0 (the dock frame's own), its marker after the drain
    if post ~= 0 or actual.f ~= 0 then return result("error", "bad_pose", { why = "a re-anchor is at the dock, facing 0" }) end
    if ask(self.fixture.observeMarker, copy(actual), self.deps.turtle) ~= true then
      return result("blocked", "dock_unverified", { station = 0 })
    end
  elseif snap.pending then
    local from = snap.pending.from
    local to = pose.nextPose(from, snap.pending.op)
    if not samePose(actual, from) and not samePose(actual, to) then
      return result("blocked", "not_a_candidate", { candidates = { copy(from), to } })
    end
  end
  local flag = nil
  if snap.action and post ~= snap.action.station then
    if not reanchor then return result("blocked", "action_station", { station = snap.action.station }) end
    flag = true
  end
  local nextSnap = copy(snap)
  nextSnap.known, nextSnap.pose, nextSnap.pending, nextSnap.localConfirm = true, copy(actual), nil, nil
  nextSnap.post, nextSnap.reanchored = post, flag
  local ctx = { route = self.route, fixture = self.fixture, lockChecked = true }
  if check(nextSnap, ctx) then
    nextSnap.phase = derivePhase(nextSnap, post)
    local bad, why = check(nextSnap, ctx)
    if bad then return result("blocked", "confirm_illegal", { why = bad .. ": " .. tostring(why) }) end
  end
  local before = copy(snap)
  if reanchor and snap.pass ~= nil and snap.pass.kind == "product" then
    -- the operator moved the turtle by hand: the visits not yet performed are cancelled, durably, with the confirmation
    nextSnap.pass.cancelled = true
    snap.pass = nextSnap.pass
  end
  snap.reanchored, snap.localConfirm, snap.phase = nextSnap.reanchored, nil, nextSnap.phase
  local _, detail = self.core:settle(actual, "confirmed", reanchor and "reanchor" or "local")
  if detail and detail.saveFailed then
    replace(snap, before)
    return saveFailed(self)
  end
  return result("ok", "confirmed")
end

-- reconfigurable() -> Result | nil: why the module is not settled enough to take a new setup (nil when it is).
-- reconfigure replaces the locked setup (the whole module's setup, never its dock) at the verified, settled dock, in one write: the
-- snapshot is the authority, so the caller writes its config projection only after this returned ok. The module must be
-- parked with a known pose, no pending move, no pass, no action and no hold of any kind; the dock's location and marker stay
-- those of the saved setup, and the new fixture's marker must be seen above the dock now. What belonged to the old posts
-- (product deadline, misses, last product outcome) is dropped, the breeding cooldown and the Weak cooldown are kept.
-- Result: ok "reconfigured"; blocked: not_settled, not_at_dock, action_pending, pass_pending, herd_hold, input_hold, product_hold,
-- dock_changed (location or marker), dock_unverified; error: bad_config (detail.why), save_failed (the latch is set and the
-- snapshot in memory is the saved one again).
function Journal:reconfigurable()
  if self.fault then return saveFailed(self) end
  local snap = self.snap
  if not snap.known or snap.pending ~= nil or snap.localConfirm ~= nil then return result("blocked", "not_settled") end
  if snap.post ~= 0 or snap.pose.f ~= 0 then return result("blocked", "not_at_dock", { station = snap.post }) end
  if snap.action ~= nil then return result("blocked", "action_pending", { station = snap.action.station }) end
  if snap.pass ~= nil then return result("blocked", "pass_pending") end
  if snap.herdHold ~= nil then return result("blocked", "herd_hold", { station = snap.herdHold.faces[1] }) end
  if snap.inputHold ~= nil then return result("blocked", "input_hold") end
  if snap.productHold ~= nil then return result("blocked", "product_hold", { station = snap.productHold[1].station }) end
end

function Journal:reconfigure(cfg, route_, fixture)
  local refused = self:reconfigurable()
  if refused then return refused end
  local snap = self.snap
  if type(cfg) ~= "table" or type(route_) ~= "table" or type(fixture) ~= "table" then
    return result("error", "bad_config", { why = "setup, route and fixture are required" })
  end
  local valid, why = config.validate(cfg, function(key) if key == fixture.key then return fixture end end)
  if not valid then return result("error", "bad_config", { why = why }) end
  local compiled, compileWhy = route.compile(valid, fixture)
  if not compiled then return result("error", "bad_config", { why = compileWhy }) end
  if type(route_.fingerprint) ~= "string" or compiled.fingerprint ~= route_.fingerprint then
    return result("error", "bad_config", { why = "the route is not the setup's" })
  end
  local old = snap.locked.dock
  if valid.dock.x ~= old.x or valid.dock.y ~= old.y or valid.dock.z ~= old.z or valid.dock.f ~= old.f
    or compiled.setup.markers.dock ~= self.route.setup.markers.dock then
    return result("blocked", "dock_changed", { station = 0 })
  end
  self:drain()
  if ask(fixture.observeMarker, { x = 0, y = 0, z = 0, f = 0 }, self.deps.turtle) ~= true then
    return result("blocked", "dock_unverified", { station = 0 })
  end
  local nextSnap = copy(snap)
  nextSnap.locked, nextSnap.fingerprint = copy(valid), compiled.fingerprint
  nextSnap.nextProductMs, nextSnap.productMisses, nextSnap.productLast = nil, nil, nil
  nextSnap.lastResult = { kind = "ok", code = "reconfigured" }
  nextSnap.phase = "dock"
  local bad, badWhy = check(nextSnap, { route = compiled, fixture = fixture })
  if bad then return result("error", "bad_config", { why = bad .. ": " .. tostring(badWhy) }) end
  local before = copy(snap)
  local parts = { cfg = self.cfg, route = self.route, fixture = self.fixture, stations = self.stations }
  self.cfg, self.route, self.fixture, self.stations = valid, compiled, fixture, compiled.setup.stations
  replace(self.snap, nextSnap)
  local called, saved = pcall(self.core.save, self.core)
  if not called or not saved then
    replace(self.snap, before)
    self.cfg, self.route, self.fixture, self.stations = parts.cfg, parts.route, parts.fixture, parts.stations
    if not called then error(saved, 0) end
    return saveFailed(self)
  end
  return result("ok", "reconfigured")
end

return M
