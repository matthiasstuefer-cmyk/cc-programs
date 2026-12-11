-- ranch.breed: spend one local breeding permit. Shaka's local check arms one in-memory Permit; the worker feeds
-- breeder A (station 1) and, only after A's accepted return with the exact one-item debit and inside the 15-second
-- pairing window of the same live pass, breeder B (station 2). Each feed is one turtle.place() with the species'
-- plain feed selected outside the fuel slot, journaled first, judged afterwards by the slot deltas of the whole
-- inventory. Nothing here moves the turtle, scans animals or reads the clock for anything but those two deadlines.
--
-- Entry points (Ctx = { cfg, species, fixture, route, journal, nav, deps }; Result = ranch Result):
--   authorize(ctx, check) -> Permit | nil, Result   at a settled, eligible dock, called last before departure
--   feed(ctx, permit, station) -> Result, FeedOutcome | nil   station 1 (A), then 2 (B), the turtle at that work face
--   checkWindow(ctx) -> Result          the pairing deadline, for the worker to ask before each B-bound step
--   recover(ctx) -> Result              end any saved pair after a restart, settle its feed intent by the slot deltas
--   complete(ctx) -> Result             at the dock: the pair's outcomes into lastResult, the pass cleared
--   checkHerd(ctx, check) -> Result, Counts | nil   a local count (and, when the faces are clear, release of the hold)
--   held(ctx, station) -> boolean       whether a breeder face is on the herd hold (product work skips it); true when
--                                       the context or the station cannot be read
--   cancel(ctx, permit) -> Result       drop an unused permit (Pause)
-- LocalCheck = { adults, young, adultA, adultB, facesClear, priorAccounted, confirmed, birthObserved? }: whole
-- counts and booleans, nothing else (a Counts table or a core's observation is not a check). Permit = { counts,
-- armedMs } is a token: only a permit this module made for this journal, still live, is spent, and a restart ends it.
-- A permit also expires 15 seconds after it was armed (its armedMs): the pairing window of the plan is A to B, and
-- a permit that waited longer than a departure takes is stale, so this is the conservative reading.
-- Result codes (kind): authorize -- blocked: paused, cancelled, bad_counts, breeder_missing (detail.station),
--   face_blocked, birth_unresolved, too_few_adults, herd_hold (detail.faces), not_at_dock, pass_pending, input_hold,
--   action_pending, plus nav's dock codes; wait: population_full, breed_wait (detail.amount = seconds left), need_items
--   (detail.itemId = the feed, amount = missing); error: bad_ctx, bad_check, bad_clock, save_failed.
--   feed -- ok: a_fed, paired; wait: station_miss (nothing spent); blocked: feed_uncertain, permit_invalid, window_expired,
--   paused, bad_phase, herd_hold, inventory_unreadable (the intent stays: recover settles it), intent_refused, plus nav's
--   face codes (face_mismatch, marker_changed, wrong_facing, not_at_post, ...); error: bad_station, bad_clock, save_failed.
--   recover -- ok: none, unspent (the feed was not spent and the hold is gone); blocked: feed_spent, feed_uncertain
--   (the hold stays until checkHerd clears it), inventory_unreadable.
-- Reading: a debit is the whole story of a call. One feed item gone from the selected slot, nothing else changed and
-- place() true is an accepted feed; place() false with that debit, any other change, or no boolean at all (recovery)
-- is spent and uncertain. No debit with place() true is uncertain too; no debit and place() false (or no call) is
-- conclusively unspent. A feed outcome never says a birth happened.
local util = require("turtle_lib.util")
local stream = require("turtle_lib.state_stream")
local journal = require("ranch.journal")
local depot = require("ranch.depot")
local config = require("ranch.config")

local copy, isInt = util.copy, util.isInt
local ask = journal.ask
local TERMINATED = stream.TERMINATED
local FUEL_SLOT = journal.FUEL_SLOT

local M = {}

-- the pairing window: from A's intent to the B call, and from authorize to the A intent (one live pass)
M.WINDOW_MS = 15000
local CHECK_KEYS = { adults = true, young = true, adultA = true, adultB = true, facesClear = true, priorAccounted = true,
  confirmed = true, birthObserved = true }

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

local function ok(code, detail) return result("ok", code, detail) end

local function saveFailed(j)
  return result("error", "save_failed", { why = j.faultWhy })
end

-- Permits this module made: permit -> { j = journal, stage = "armed" | "a_done" | "dead" }; and the one live
-- permit of each journal.
local permits = setmetatable({}, { __mode = "k" })
local live = setmetatable({}, { __mode = "k" })

-- The parts of a Ctx, or nil, a bad_ctx Result. Read inside a protected call: a context that throws is no context.
local function open(ctx, breeding)
  local called, c = pcall(function()
    if type(ctx) ~= "table" then return nil end
    local cfg, sp, fixture, j, nv, deps = ctx.cfg, ctx.species, ctx.fixture, ctx.journal, ctx.nav, ctx.deps
    if type(cfg) ~= "table" or type(sp) ~= "table" or type(fixture) ~= "table" or type(j) ~= "table"
      or type(j.snap) ~= "table" or type(nv) ~= "table" or type(deps) ~= "table" or type(deps.turtle) ~= "table"
      or type(deps.nowMs) ~= "function" then
      return nil
    end
    if not isInt(cfg.keepAdults) or not isInt(cfg.populationCap) or not isInt(fixture.capacity) or type(sp.feedId) ~= "string" then
      return nil
    end
    -- only breeding needs the two-post module: counts and the rest serve every module
    if breeding and (cfg.stations ~= 2 or not isInt(cfg.breedSeconds) or cfg.breedSeconds < 300) then return nil end
    return { cfg = cfg, sp = sp, fixture = fixture, j = j, nav = nv, deps = deps, turtle = deps.turtle, ctx = ctx,
      feedId = sp.feedId }
  end)
  if not called then
    if c == TERMINATED then error(c, 0) end
    c = nil
  end
  if not c then return nil, result("error", "bad_ctx") end
  return c
end

-- The UTC milliseconds now, nil when the clock gives anything else than a whole number in range.
local function clock(c)
  local called, now = pcall(c.deps.nowMs)
  if not called then
    if now == TERMINATED then error(now, 0) end
    return nil
  end
  if isInt(now) and now >= 0 and now <= config.SAFE then return now end
end

local function badClock() return result("error", "bad_clock") end

-- A plain copy of a LocalCheck, or nil: whole counts, booleans, no other key. Read inside a protected call.
local function readCheck(raw)
  return ask(function()
    if type(raw) ~= "table" then return nil end
    for key in pairs(raw) do
      if not CHECK_KEYS[key] then return nil end
    end
    local check = { adults = raw.adults, young = raw.young, adultA = raw.adultA, adultB = raw.adultB,
      facesClear = raw.facesClear, priorAccounted = raw.priorAccounted, confirmed = raw.confirmed,
      birthObserved = raw.birthObserved }
    if not isInt(check.adults) or not isInt(check.young) then return nil end
    for _, key in ipairs({ "adultA", "adultB", "facesClear", "priorAccounted", "confirmed" }) do
      if type(check[key]) ~= "boolean" then return nil end
    end
    if check.birthObserved ~= nil and type(check.birthObserved) ~= "boolean" then return nil end
    return check
  end)
end

local function commit(c, patch)
  local r = c.j:commit(patch)
  if r.kind == "ok" then return nil end
  if r.code == "save_failed" then return r end
  return result("blocked", "intent_refused", r.detail)
end

-- The plain feed item aboard: the lowest slot outside the fuel slot with exactly the species' feed (no components),
-- and how many such items there are in all.
local function feedSlot(c, scan)
  local plainScan = { size = scan.size, free = scan.free, slots = {} }
  local total = 0
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if item and slot ~= FUEL_SLOT and item.name == c.feedId and item.nbt == nil then
      plainScan.slots[slot] = item
      total = total + item.count
    end
  end
  return depot.supplySlot(plainScan, c.feedId), total
end

local function faces()
  return { 1, 2 }
end

local function pairOf(snap)
  return snap.pass and snap.pass.pair or nil
end

---------------------------------------------------------------------------------------------- authorize

-- The local check arms one permit when everything the plan asks of it holds right now. Nothing is saved: the permit
-- is spent by the feed that journals it, and a restart or Pause drops it. Called at the settled dock, last before
-- the departure (supplies and fuel are staged by then), because the window starts here.
function M.authorize(ctx, rawCheck)
  local c, bad = open(ctx, true)
  if not c then return nil, bad end
  local check = readCheck(rawCheck)
  if not check then return nil, result("error", "bad_check") end
  local j = c.j
  if j:latched() then return nil, saveFailed(j) end
  local snap = j.snap
  if snap.paused then return nil, result("blocked", "paused") end
  if not check.confirmed then return nil, result("blocked", "cancelled") end
  if check.adults < 0 or check.young < 0 or check.adults + check.young > c.fixture.capacity then
    return nil, result("blocked", "bad_counts", { amount = c.fixture.capacity })
  end
  if not check.adultA then return nil, result("blocked", "breeder_missing", { station = 1 }) end
  if not check.adultB then return nil, result("blocked", "breeder_missing", { station = 2 }) end
  if not check.facesClear then return nil, result("blocked", "face_blocked") end
  if not check.priorAccounted then return nil, result("blocked", "birth_unresolved") end
  if check.adults < math.max(2, c.cfg.keepAdults) then return nil, result("blocked", "too_few_adults", { amount = check.adults }) end
  if check.adults + check.young >= c.cfg.populationCap then
    return nil, result("wait", "population_full", { amount = check.adults + check.young })
  end
  if snap.herdHold ~= nil then return nil, result("blocked", "herd_hold", { candidates = nil, station = snap.herdHold.faces[1] }) end
  if snap.action ~= nil then return nil, result("blocked", "action_pending", { station = snap.action.station }) end
  if snap.inputHold ~= nil then return nil, result("blocked", "input_hold", { slots = copy(snap.inputHold.slots) }) end
  if snap.pass ~= nil then return nil, result("blocked", "pass_pending") end
  if snap.phase ~= "dock" or not c.nav:atDock() then return nil, result("blocked", "not_at_dock", { station = snap.post }) end
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return nil, docked end
  local now = clock(c)
  if not now then return nil, badClock() end
  if snap.nextBreedMs ~= nil and now < snap.nextBreedMs then
    return nil, result("wait", "breed_wait", { amount = math.ceil((snap.nextBreedMs - now) / 1000) })
  end
  local scan, unreadable = depot.readScan(ctx)
  if not scan then return nil, unreadable end
  local _, total = feedSlot(c, scan)
  if total < 2 then return nil, result("wait", "need_items", { itemId = c.feedId, amount = 2 - total }) end
  -- the read above can have taken time: the permit starts at the moment it is armed
  now = clock(c)
  if not now then return nil, badClock() end
  local permit = { counts = { adults = check.adults, young = check.young, source = "operator", observedMs = now },
    armedMs = now }
  local previous = live[j]
  if previous and permits[previous] then permits[previous].stage = "dead" end
  permits[permit] = { j = j, stage = "armed" }
  live[j] = permit
  return permit, ok("armed", { itemId = c.feedId, amount = 2 })
end

function M.cancel(ctx, permit)
  local c, bad = open(ctx)
  if not c then return bad end
  local rec = type(permit) == "table" and permits[permit] or nil
  if rec and rec.j == c.j then rec.stage = "dead" end
  if live[c.j] == permit then live[c.j] = nil end
  return ok("cancelled")
end

---------------------------------------------------------------------------------------------- outcomes

-- What one call did, from the slot deltas of the whole inventory. `placed` = place()'s boolean, nil when it is not
-- known (recovery, or the call raised); `called` = whether the call was made at all.
local function classify(c, action, after, placed, called)
  local d = depot.slotDeltas(action.before, after)
  if not d then return nil end
  local spent, other = 0, false
  for slot, loss in pairs(d.loss) do
    if loss.name == c.feedId and loss.nbt == nil then spent = spent + loss.count else other = true end
    if slot ~= action.slot then other = true end
  end
  if next(d.gain) ~= nil then other = true end
  local out = { station = action.station, spent = spent, accepted = false, uncertain = false }
  if spent == 0 and not other then
    -- nothing changed: the call never happened or took nothing; a call that claimed success is contradicted
    out.uncertain = called == true and placed == true
  elseif spent == 1 and not other and placed == true then
    out.accepted = true
  else
    out.uncertain = true
  end
  return out
end

-- What a refusal that ended the pair keeps of its Result: kind, code and the plain facts of its detail.
local function causeOf(r)
  local cause = { kind = r.kind, code = r.code }
  if type(r.detail) == "table" then
    local detail = {}
    for _, key in ipairs({ "station", "side", "itemId", "expectedId", "amount" }) do
      local v = r.detail[key]
      if (key == "station" or key == "amount") and isInt(v) and v >= 0 then detail[key] = v
      elseif key ~= "station" and key ~= "amount" and type(v) == "string" and #v <= 100 then detail[key] = v end
    end
    if next(detail) ~= nil then cause.detail = detail end
  end
  return cause
end

local function summary(out)
  return { station = out.station, spent = out.spent, accepted = out.accepted, uncertain = out.uncertain }
end

-- The Result for an outcome that is not an accepted feed.
local function failure(out)
  if out.uncertain then return result("blocked", "feed_uncertain", { station = out.station, amount = out.spent }) end
  return result("wait", "station_miss", { station = out.station, amount = out.spent })
end

local function holdReason(pairOut, outcome)
  if outcome and outcome.uncertain then return "feed_uncertain" end
  if pairOut and pairOut.uncertain then return "feed_uncertain" end
  return "feed_spent"
end

-- The patch that settles `action` with outcome `out`: the pair moves on (or ends), the hold follows what is known.
local function settlePatch(snap, action, out, cause)
  local pair = copy(pairOf(snap))
  local patch = { action = journal.CLEAR }
  -- a verified dock re-anchor is over with its intent: the turtle is at the dock and its phase is the dock's
  if snap.reanchored then
    patch.reanchored = journal.CLEAR
    patch.phase = "dock"
  end
  if cause and not out.accepted and out.spent == 0 and not out.uncertain then pair.cause = causeOf(cause) end
  if action.station == 1 then
    pair.a = out
    if out.accepted then
      pair.stage = "a_committed"
      patch.herdHold = { faces = faces(), reason = "feed_spent" }
    else
      pair.stage = "ended"
      if out.spent == 0 and not out.uncertain then
        patch.herdHold = journal.CLEAR
      else
        patch.herdHold = { faces = faces(), reason = "feed_uncertain" }
      end
    end
  else
    pair.b = out
    pair.stage = "ended"
    patch.herdHold = { faces = faces(), reason = holdReason(pair.a, out) }
  end
  patch.pass = { post = snap.pass.post, kind = "breed", pair = pair }
  return patch
end

-- Reads the inventory and settles the saved feed intent. mode "live": the call's boolean and whether it was made are
-- known (`placed`, `called`); "recover": neither. Returns Result, FeedOutcome | nil.
local function settle(c, placed, called, cause)
  local snap = c.j.snap
  local action = copy(snap.action)
  local after, unreadable = depot.readScan(c.ctx)
  if not after then return unreadable, nil end
  local out = classify(c, action, after, placed, called)
  if not out then return result("blocked", "inventory_unreadable"), nil end
  local failed = commit(c, settlePatch(snap, action, out, cause))
  if failed then return failed, out end
  return nil, out
end

---------------------------------------------------------------------------------------------- feed

-- The saved pair ends without a feed at B (a refusal before any intent): B is conclusively unspent.
local function endPair(c, patchOut, cause)
  local snap = c.j.snap
  local pair = copy(pairOf(snap))
  if not pair or pair.stage ~= "a_committed" then return nil end
  pair.b = patchOut
  pair.cause = cause and causeOf(cause) or nil
  pair.stage = "ended"
  return commit(c, { pass = { post = snap.pass.post, kind = "breed", pair = pair } })
end

local function slotIs(c, slot, want)
  local now = c.turtle.getItemDetail(slot, true)
  return type(now) == "table" and now.name == want.name and now.count == want.count and now.nbt == want.nbt
end

-- A refusal before the intent is written: nothing is saved. Returns a Result or nil.
local function precheck(c, rec, permit, station, now)
  local j, snap = c.j, c.j.snap
  if j:latched() then return saveFailed(j) end
  if snap.paused then return result("blocked", "paused") end
  if snap.action ~= nil then return result("blocked", "action_pending", { station = snap.action.station }) end
  if snap.inputHold ~= nil then return result("blocked", "input_hold", { slots = copy(snap.inputHold.slots) }) end
  if snap.phase ~= "outbound" and snap.phase ~= "work" then return result("blocked", "bad_phase", { station = station }) end
  local pair = pairOf(snap)
  if station == 1 then
    if snap.herdHold ~= nil then return result("blocked", "herd_hold", { station = snap.herdHold.faces[1] }) end
    if snap.pass ~= nil and ((snap.pass.kind ~= nil and snap.pass.kind ~= "breed") or snap.pass.pair ~= nil) then
      return result("blocked", "pass_pending")
    end
    if now - permit.armedMs > M.WINDOW_MS or now < permit.armedMs then return result("blocked", "window_expired", { station = 1 }) end
  else
    if not pair or pair.stage ~= "a_committed" then return result("blocked", "permit_invalid") end
    if now - pair.startedMs > M.WINDOW_MS or now < pair.startedMs then return result("blocked", "window_expired", { station = 2 }) end
  end
  local face = c.nav:verifyFace(station)
  if face.kind ~= "ok" then return face end
end

-- One feed at breeder face `station`: 1 with a live armed permit, 2 after A's accepted return.
function M.feed(ctx, permit, station)
  -- the one consumption point: a permit the station asks for is spent the moment it is presented, before anything
  -- else is looked at, so no return or error below can leave it usable (A's accepted return re-arms it for B only)
  local rec = type(permit) == "table" and permits[permit] or nil
  local presented = rec ~= nil and rec.stage == (station == 1 and "armed" or station == 2 and "a_done" or "")
  if presented then rec.stage = "dead" end
  local c, bad = open(ctx, true)
  if not c then return bad, nil end
  if station ~= 1 and station ~= 2 then return result("error", "bad_station"), nil end
  if not presented or rec.j ~= c.j then return result("blocked", "permit_invalid", { station = station }), nil end
  local now = clock(c)
  local j = c.j
  local refusal = not now and badClock() or precheck(c, rec, permit, station, now)
  local scan, slot
  if not refusal then
    local unreadable
    scan, unreadable = depot.readScan(ctx)
    if not scan then
      refusal = unreadable
    else
      local total
      slot, total = feedSlot(c, scan)
      if slot == nil or total < (station == 1 and 2 or 1) then
        refusal = result("wait", "need_items", { itemId = c.feedId, amount = (station == 1 and 2 or 1) - total })
      end
    end
  end
  if refusal then
    -- a pair in flight ends with its B refused: nothing more is fed. A refused A saved nothing.
    if station == 2 then
      rec.stage = "dead"
      local unspent = { station = 2, spent = 0, accepted = false, uncertain = false }
      if refusal.code ~= "save_failed" then
        local failed = endPair(c, unspent, refusal)
        if failed then return failed, nil end
      end
      return refusal, unspent
    end
    return refusal, nil
  end

  -- the intent: nothing else is saved before it, and it carries the provisional hold, the attempt time and the pair
  local action = { kind = "feed", station = station, slot = slot, before = depot.plainScan(scan), startedMs = now }
  local patch = { phase = "work", action = action }
  if station == 1 then
    patch.pass = { post = 1, kind = "breed", pair = { stage = "unspent", startedMs = now } }
    patch.herdHold = { faces = faces(), reason = "feed_uncertain" }
    patch.nextBreedMs = now + c.cfg.breedSeconds * 1000
  end
  local failed = commit(c, patch)
  if failed then return failed, nil end
  -- the last look before the call: the face again, then (non-yielding) the slot, the deadline and the one place
  local placed, called, guard = nil, false, nil
  local chosen = ask(c.turtle.getSelectedSlot)
  local again = c.nav:verifyFace(station)
  if again.kind ~= "ok" then
    guard = again
  else
    local pairStart = station == 2 and pairOf(j.snap).startedMs or nil
    local want = scan.slots[slot]
    local ranCalls, err = pcall(function()
      c.turtle.select(slot)
      if not slotIs(c, slot, want) then
        guard = result("blocked", "inventory_changed", { itemId = c.feedId })
        return
      end
      local at = clock(c)
      if not at then
        guard = badClock()
      elseif pairStart and (at - pairStart > M.WINDOW_MS or at < pairStart) then
        guard = result("blocked", "window_expired", { station = 2 })
      else
        called = true
        placed = c.turtle.place() == true
      end
    end)
    if not ranCalls and err == TERMINATED then error(err, 0) end
  end

  if isInt(chosen) then ask(c.turtle.select, chosen) end
  local failedSettle, out = settle(c, placed, called, guard)
  if failedSettle then return failedSettle, out end
  if station == 1 and out.accepted then rec.stage = "a_done" end
  if guard and not out.accepted and out.spent == 0 and not out.uncertain then return guard, out end
  if out.accepted then
    return ok(station == 1 and "a_fed" or "paired", { station = station, amount = 1, itemId = c.feedId }), out
  end
  return failure(out), out
end

-- The pairing deadline between A and B: the worker asks before every step toward B. Past the window the pair ends
-- unspent at B (nothing more is fed), the hold stays.
function M.checkWindow(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  if c.j:latched() then return saveFailed(c.j) end
  local pair = pairOf(c.j.snap)
  if not pair or pair.stage ~= "a_committed" then return result("blocked", "permit_invalid", { station = 2 }) end
  local now = clock(c)
  if not now then return badClock() end
  if now - pair.startedMs <= M.WINDOW_MS and now >= pair.startedMs then return ok() end
  local rec = permits[live[c.j]]
  if rec then rec.stage = "dead" end
  local expired = result("blocked", "window_expired", { station = 2 })
  local failed = endPair(c, { station = 2, spent = 0, accepted = false, uncertain = false }, expired)
  if failed then return failed end
  return expired
end

---------------------------------------------------------------------------------------------- recover

-- The attempt that spent (or may have spent) feed, else the last one made: what a notice names.
local function newsOf(pair)
  if not pair then return nil end
  local a, b = pair.a, pair.b
  if b and (b.spent > 0 or b.uncertain) then return b end
  return a or b
end

local function holdResult(snap)
  local hold = snap.herdHold
  if not hold then return ok("none") end
  local news = newsOf(pairOf(snap))
  return result("blocked", hold.reason, { station = news and news.station or hold.faces[1], amount = news and news.spent or nil })
end

-- A restart ends every saved pair. A feed intent is settled from the live inventory (drained first): the call may or
-- may not have landed, and what it took is recorded without ever claiming it was accepted. The gap after A (no
-- intent, B not started) ends the pair with B unspent. Nothing is fed here, and the confirmation is gone with the
-- permit that held it.
function M.recover(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  local j = c.j
  if j:latched() then return saveFailed(j) end
  local previous = live[j]
  if previous and permits[previous] then permits[previous].stage = "dead" end
  live[j] = nil
  local snap = j.snap
  local action, pair = snap.action, pairOf(snap)
  if action ~= nil and action.kind == "feed" then
    local failed, out = settle(c, nil, nil)
    if failed then return failed end
    if out.spent == 0 and not out.uncertain and c.j.snap.herdHold == nil then return ok("unspent", { station = out.station, amount = 0 }) end
    return holdResult(j.snap)
  end
  if pair ~= nil and pair.stage == "a_committed" then
    local failed = endPair(c, { station = 2, spent = 0, accepted = false, uncertain = false })
    if failed then return failed end
  end
  return holdResult(j.snap)
end

---------------------------------------------------------------------------------------------- complete

-- At the dock after a pass: the pair's bounded outcomes become lastResult and the pass is cleared. A pair that is not
-- over (an intent saved, or A done and B never fed) is ended by recover first.
function M.complete(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  local j = c.j
  if j:latched() then return saveFailed(j) end
  local snap = j.snap
  local pair = pairOf(snap)
  if not pair then return ok("none") end
  if snap.action ~= nil then return result("blocked", "action_pending", { station = snap.action.station }) end
  if snap.phase ~= "dock" or not c.nav:atDock() then return result("blocked", "not_at_dock", { station = snap.post }) end
  if pair.stage ~= "ended" then
    local ended = M.recover(ctx)
    if ended.code == "inventory_unreadable" or ended.code == "save_failed" then return ended end
    pair = pairOf(j.snap)
  end
  local a, b = pair.a, pair.b
  local last
  if a and a.accepted and b and b.accepted then
    last = ok("paired", { amount = 2 })
  elseif (a and a.uncertain) or (b and b.uncertain) then
    last = result("blocked", "feed_uncertain", { amount = (a and a.spent or 0) + (b and b.spent or 0) })
  elseif pair.cause then
    -- the refusal as it was (kind, code and its facts), with the station it was made at
    local cause = pair.cause
    last = result(cause.kind, cause.code, copy(cause.detail or {}))
    last.detail.station = last.detail.station or (b and 2 or 1)
    if last.detail.amount == nil then last.detail.amount = (a and a.spent or 0) + (b and b.spent or 0) end
  else
    last = result("wait", "station_miss", { station = (a and a.accepted) and 2 or 1,
      amount = (a and a.spent or 0) + (b and b.spent or 0) })
  end
  last.detail.a, last.detail.b = a and summary(a) or nil, b and summary(b) or nil
  local failed = commit(c, { lastResult = last, pass = journal.CLEAR })
  if failed then return failed end
  return last
end

---------------------------------------------------------------------------------------------- herd

-- A local count of the herd. It never arms a permit; it can release the hold when Shaka reports both faces clear and
-- the earlier attempt accounted for. Counts come back even when the herd is at or over the cap.
function M.checkHerd(ctx, rawCheck)
  local c, bad = open(ctx)
  if not c then return bad, nil end
  local check = readCheck(rawCheck)
  if not check then return result("error", "bad_check"), nil end
  if c.j:latched() then return saveFailed(c.j), nil end
  if not check.confirmed then return result("blocked", "cancelled"), nil end
  if check.adults < 0 or check.young < 0 or check.adults + check.young > c.fixture.capacity then
    return result("blocked", "bad_counts", { amount = c.fixture.capacity }), nil
  end
  local j = c.j
  local snap = j.snap
  if snap.action ~= nil then return result("blocked", "action_pending", { station = snap.action.station }), nil end
  local pair = pairOf(snap)
  if pair ~= nil and pair.stage ~= "ended" then return result("blocked", "pair_in_flight"), nil end
  local now = clock(c)
  if not now then return badClock(), nil end
  local counts = { adults = check.adults, young = check.young, source = "operator", observedMs = now }
  local detail = { birthObserved = check.birthObserved, amount = math.max(0, check.adults - c.cfg.keepAdults) }
  if snap.herdHold == nil then return ok("checked", detail), counts end
  if not (check.facesClear and check.priorAccounted) then
    return result("wait", "herd_hold", { station = snap.herdHold.faces[1] }), counts
  end
  if j:latched() then return saveFailed(j), nil end
  local failed = commit(c, { herdHold = journal.CLEAR })
  if failed then return failed, nil end
  return ok("hold_cleared", detail), counts
end

-- Fails closed: a context or a station it cannot read is a held face (nothing works a face it cannot vouch for).
function M.held(ctx, station)
  local c = open(ctx)
  if not c or not isInt(station) then return true end
  local called, held = pcall(function()
    local stations = c.cfg.stations
    if not isInt(stations) or station < 1 or station > stations then return true end
    local hold = c.j.snap.herdHold
    if hold == nil then return false end
    -- a hold whose faces are not a plain, non-empty sequence of posts cannot be read: held. Raw reads only: a
    -- metatable (an __index that supplies a face, an __pairs) is an oddity, never evidence
    if getmetatable(hold) ~= nil then return true end
    local faces = rawget(hold, "faces")
    if type(faces) ~= "table" or getmetatable(faces) ~= nil then return true end
    local n = 0
    for _ in next, faces do n = n + 1 end
    if n == 0 then return true end
    local found = false
    for i = 1, n do
      local face = rawget(faces, i)
      if not isInt(face) then return true end
      if face == station then found = true end
    end
    return found
  end)
  if not called then
    if held == TERMINATED then error(held, 0) end
    return true
  end
  return held == true
end

return M
