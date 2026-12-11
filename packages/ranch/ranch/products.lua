-- ranch.products: milk and shear natively, leave egg collection passive. A product pass is a saved list of jobs
-- (journal pass kind "product": jobs, nextJob); each milk or wool job is one turtle.place() at its work face with the
-- job's one supply selected (a single Empty Bucket, or Shears), journaled first, judged afterwards by the slot deltas
-- of the whole inventory. The place() boolean is never evidence: the effects are. An egg job is one dock-side capacity
-- check and moves nothing. Nothing here moves the turtle, picks anything up, delivers or searches for a way.
--
-- Entry points (Ctx = { cfg, species, fixture, route, journal, nav, deps }; Result = ranch Result):
--   jobs(ctx) -> ProductJob[], Result?      the fixture's jobs for the config, without the faces a product hold or the
--                                           herd hold keeps off (the Result names the first thing that removed one)
--   need(ctx, jobs) -> Need | nil, Result   what depot.preflight stages for these jobs
--   begin(ctx, jobs) -> Result              at the settled dock: save the pass (jobs the fixture allows, in its order)
--   run(ctx, job) -> Result, ProductOutcome | nil   the pass's next job; at its face for milk and wool, at the dock for eggs
--   skip(ctx, job) -> Result                consume the pass's next job without any action (a job the worker gives up)
--   recover(ctx) -> Result, ProductOutcome | nil    settle a saved product intent by the slot deltas, never replay it
--   complete(ctx) -> Result                 at the dock: every job consumed, the pass cleared
--   clearHold(ctx, stations?) -> Result     at the verified dock, after a local review of those posts (nil = all): drop their holds
--   held(ctx, station) -> boolean           whether a work post is on the product hold
-- ProductJob = { kind = "milk" | "wool" | "eggs", station }, ProductOutcome = { job, code, cargoGained, toolChanged?
-- (wool only), uncertain }. Outcome codes: milked, sheared, tool_broke (sheared and the last use broke the shears), miss
-- (no qualifying effect, whatever place() said), unspent (nothing happened and the call may not have been made: a
-- guard stopped it, or recovery found no effect), held (an unexpected change; the station is held), checked and full (eggs).
-- Fixture callbacks: the product ones are documented in the header of ranch/nav.lua. Every answer is read inside a
-- protected call and shape-checked; a callback that cannot answer is no evidence. productDelta can only confirm what the slot deltas show
-- (same code, same cargo, same tool change) or downgrade it to uncertain; anything else is a fixture fault and holds the
-- station. Slot deltas that no job explains (another item gained or lost, anything in the fuel slot, a Water Bucket, a
-- milk bucket without the one debit) hold the station too. A hold survives restarts and clears only at the dock.
-- Result codes (kind):
--   run -- ok: milked, sheared, tool_broke, checked; wait: station_miss (detail.amount = misses in a row), need_items
--   (itemId, amount, station), inventory_full, plus depot's collector codes for eggs; blocked: milk_uncertain,
--   shear_uncertain, the hold codes (unexpected_change, water_bucket, fixture_fault, repeated_miss: the station is now
--   held), product_hold, herd_hold, supply_not_single, inventory_changed (the last look stopped the call; nothing
--   happened), inventory_unreadable (the intent stays: recover settles it), job_not_allowed, paused, action_pending, input_hold, no_pass,
--   pass_done, job_mismatch, bad_phase, not_at_dock (eggs), fixture_fault, intent_refused, plus nav's face codes;
--   error: bad_ctx, bad_job, save_failed.
-- Everything a restart must not forget is saved in the commit that consumes the job: every held station
-- (productHold: one entry per station), the misses in a row (productMisses), the outcome (productLast).
-- A saved cursor is no qualification: `run` asks the fixture's productJobs again before anything else (job_not_allowed).
-- Spill room: the dock preflight proves the worst case of the whole pass for the one spill receiver (it sits at the dock,
-- out of reach of the work faces, and no receiver is shared); the work-face call only re-checks what the turtle itself
-- takes in (productFits and the supply scan), never the receiver.
-- A tool that is still there but changed in any way beyond one point of wear (a bigger jump, a repair, another maximum,
-- other components) is an unexplained mutation: shear_uncertain, and the station is held (tool_uncertain) for a local review.
local util = require("turtle_lib.util")
local stream = require("turtle_lib.state_stream")
local journal = require("ranch.journal")
local depot = require("ranch.depot")
local breed = require("ranch.breed")

local copy, isInt = util.copy, util.isInt
local ask = journal.ask
local TERMINATED = stream.TERMINATED
local FUEL_SLOT = journal.FUEL_SLOT

local M = {}

M.MISS_LIMIT = journal.PRODUCT_MISS_LIMIT
M.MAX_STACKS = 32
local WATER_BUCKET = "minecraft:water_bucket"
local OUTCOME_KEYS = { job = true, code = true, cargoGained = true, toolChanged = true, uncertain = true }

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

local function ok(code, detail) return result("ok", code, detail) end

local function saveFailed(j)
  return result("error", "save_failed", { why = j.faultWhy })
end

-- The parts of a Ctx, or nil, a bad_ctx Result. Read inside a protected call: a context that throws is no context.
local function open(ctx)
  local called, c = pcall(function()
    if type(ctx) ~= "table" then return nil end
    local cfg, sp, fixture, j, nv, deps = ctx.cfg, ctx.species, ctx.fixture, ctx.journal, ctx.nav, ctx.deps
    if type(cfg) ~= "table" or type(sp) ~= "table" or type(fixture) ~= "table" or type(j) ~= "table"
      or type(j.snap) ~= "table" or type(nv) ~= "table" or type(deps) ~= "table" or type(deps.turtle) ~= "table" then
      return nil
    end
    if type(cfg.products) ~= "string" or not isInt(cfg.stations) or type(sp.cargoIds) ~= "table" then return nil end
    local cargo = {}
    for _, id in ipairs(sp.cargoIds) do
      if type(id) ~= "string" then return nil end
      cargo[id] = true
    end
    return { cfg = cfg, sp = sp, fixture = fixture, j = j, nav = nv, deps = deps, turtle = deps.turtle, ctx = ctx,
      cargo = cargo, supplyId = sp.supplyId }
  end)
  if not called then
    if c == TERMINATED then error(c, 0) end
    c = nil
  end
  if not c then return nil, result("error", "bad_ctx") end
  return c
end

---------------------------------------------------------------------------------------------- shapes

-- A plain ProductJob, or nil: exactly kind and station, the config's product, a post the module has (station 0 for
-- eggs only), native shearing for wool. Read inside a protected call.
local function readJob(c, raw)
  return ask(function()
    if type(raw) ~= "table" then return nil end
    for key in pairs(raw) do
      if key ~= "kind" and key ~= "station" then return nil end
    end
    local kind, station = raw.kind, raw.station
    if type(kind) ~= "string" or not journal.PRODUCT_KINDS[kind] or kind ~= c.cfg.products then return nil end
    if kind == "eggs" then
      if station ~= 0 then return nil end
    elseif not isInt(station) or station < 1 or station > c.cfg.stations then
      return nil
    end
    return { kind = kind, station = station }
  end)
end

local function sameJob(a, b)
  return type(a) == "table" and type(b) == "table" and a.kind == b.kind and a.station == b.station
end

-- A plain list of distinct ProductJobs (an array, empty allowed), or nil. Read inside a protected call. The walk stops
-- at the first hole, and every entry is a job of this module, so it ends within the few jobs a module has.
local function readJobs(c, raw)
  return ask(function()
    if type(raw) ~= "table" then return nil end
    local out, n = {}, 0
    while raw[n + 1] ~= nil do
      n = n + 1
      local job = readJob(c, raw[n])
      if not job then return nil end
      for _, other in ipairs(out) do
        if sameJob(other, job) then return nil end
      end
      out[n] = job
    end
    -- nothing but the sequence
    local keys = 0
    for _ in pairs(raw) do
      keys = keys + 1
      if keys > n then return nil end
    end
    return out
  end)
end

-- A plain, checked copy of a Stack list, or nil.
local function readStacks(raw)
  return ask(function()
    if type(raw) ~= "table" then return nil end
    local n = 0
    for key in pairs(raw) do
      if not isInt(key) or key < 1 or key > M.MAX_STACKS then return nil end
      n = n + 1
    end
    local out = {}
    for i = 1, n do
      local st = raw[i]
      if not depot.validStack(st) then return nil end
      out[i] = { name = st.name, nbt = st.nbt, count = st.count, stackLimit = st.stackLimit, identityKnown = st.identityKnown }
    end
    return out
  end)
end

local function commit(c, patch)
  local r = c.j:commit(patch)
  if r.kind == "ok" then return nil end
  if r.code == "save_failed" then return r end
  return result("blocked", "intent_refused", r.detail)
end

local withHolds = journal.withHolds

-- the saved entry of a station in a { station, <field> } list (productHold, productMisses), or nil
local function entryAt(list, station)
  for _, entry in ipairs(list or {}) do
    if entry.station == station then return entry end
  end
end

local function holdAt(c, station)
  local entry = entryAt(c.j.snap.productHold, station)
  return entry and entry.code or nil
end

-- `list` with the station's entry set to `entry` (nil drops it), ascending by station; nil when it ends up empty
local function withEntry(list, station, entry)
  local out = {}
  for _, e in ipairs(list or {}) do
    if e.station ~= station then out[#out + 1] = copy(e) end
  end
  if entry ~= nil then out[#out + 1] = entry end
  table.sort(out, function(a, b) return a.station < b.station end)
  if #out == 0 then return nil end
  return out
end

-- Whether the herd hold keeps the job's face off, unless the fixture proves young stay out of reach there.
local function herdBlocked(c, job)
  if job.station == 0 or not breed.held(c.ctx, job.station) then return false end
  return ask(c.fixture.safeAfterFeed, copy(job)) ~= true
end

---------------------------------------------------------------------------------------------- jobs, need, begin

-- The jobs the fixture allows for this config now, or nil when it cannot answer.
local function fixtureJobs(c)
  return readJobs(c, ask(c.fixture.productJobs, copy(c.cfg)))
end

function M.jobs(ctx)
  local c, bad = open(ctx)
  if not c then return {}, bad end
  if c.j:latched() then return {}, saveFailed(c.j) end
  if not journal.PRODUCT_KINDS[c.cfg.products] then return {}, nil end
  local list = fixtureJobs(c)
  if not list then return {}, result("blocked", "fixture_fault") end
  local out, notice = {}, nil
  for _, job in ipairs(list) do
    local why
    if job.station ~= 0 then
      if holdAt(c, job.station) then
        why = result("blocked", "product_hold", { station = job.station })
      elseif herdBlocked(c, job) then
        why = result("blocked", "herd_hold", { station = job.station })
      end
    end
    if why then notice = notice or why else out[#out + 1] = job end
  end
  return out, notice
end

function M.need(ctx, rawJobs)
  local c, bad = open(ctx)
  if not c then return nil, bad end
  local jobs = readJobs(c, rawJobs)
  if not jobs then return nil, result("error", "bad_job") end
  local need = { farthestPost = 0, feedCount = 0, milkJobs = 0, woolJobs = 0, cargo = {} }
  local active = {}
  for _, job in ipairs(jobs) do
    if job.station > need.farthestPost then need.farthestPost = job.station end
    if job.kind == "milk" then need.milkJobs = need.milkJobs + 1 end
    if job.kind == "wool" then need.woolJobs = need.woolJobs + 1 end
    if job.kind ~= "eggs" then active[#active + 1] = copy(job) end
  end
  -- eggs stay in the passive line: nothing is carried for them
  if #active > 0 then
    local cargo = readStacks(ask(c.fixture.productCargo, active))
    if not cargo then return nil, result("blocked", "fixture_fault") end
    need.cargo = cargo
  end
  return need
end

-- Why the pass cannot take new work, or nil.
local function gate(c, ignorePause)
  local j = c.j
  if j:latched() then return saveFailed(j) end
  local snap = j.snap
  if snap.action ~= nil then return result("blocked", "action_pending", { station = snap.action.station }) end
  if snap.paused and not ignorePause then return result("blocked", "paused") end
end

function M.begin(ctx, rawJobs)
  local c, bad = open(ctx)
  if not c then return bad end
  local blocked = gate(c)
  if blocked then return blocked end
  local snap = c.j.snap
  if snap.pass ~= nil then return result("blocked", "pass_pending") end
  local jobs = readJobs(c, rawJobs)
  if not jobs then return result("error", "bad_job") end
  if #jobs == 0 then return result("blocked", "no_jobs") end
  if snap.phase ~= "dock" or not c.nav:atDock() then return result("blocked", "not_at_dock", { station = snap.post }) end
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked end
  -- the fixture's jobs, now, minus what is held: every job asked for is one of them, in their order
  local allowed = M.jobs(ctx)
  local at = 0
  for _, job in ipairs(jobs) do
    local found
    for i, candidate in ipairs(allowed) do
      if sameJob(candidate, job) then found = i end
    end
    if not found then return result("blocked", "job_not_allowed", { station = job.station }) end
    if found <= at then return result("error", "bad_job") end
    at = found
  end
  local failed = commit(c, { pass = { post = 0, kind = "product", jobs = jobs, nextJob = 1 } })
  if failed then return failed end
  return ok("begun", { amount = #jobs })
end

-- The pass and its next job, or nil, a Result.
local function cursor(c, job)
  local pass = c.j.snap.pass
  if pass == nil or pass.kind ~= "product" then return nil, result("blocked", "no_pass") end
  if pass.nextJob > #pass.jobs then return nil, result("blocked", "pass_done") end
  if not sameJob(pass.jobs[pass.nextJob], job) then return nil, result("blocked", "job_mismatch", { station = job.station }) end
  return pass
end

local function advanced(pass)
  local nextPass = copy(pass)
  nextPass.nextJob = pass.nextJob + 1
  return nextPass
end

function M.skip(ctx, rawJob)
  local c, bad = open(ctx)
  if not c then return bad end
  local blocked = gate(c, true)
  if blocked then return blocked end
  local job = readJob(c, rawJob)
  if not job then return result("error", "bad_job") end
  local pass, refusal = cursor(c, job)
  if not pass then return refusal end
  local failed = commit(c, { pass = advanced(pass) })
  if failed then return failed end
  return ok("skipped", { station = job.station })
end

function M.complete(ctx)
  local c, bad = open(ctx)
  if not c then return bad end
  local blocked = gate(c, true)
  if blocked then return blocked end
  local snap = c.j.snap
  if snap.pass == nil then return ok("none") end
  if snap.pass.kind ~= "product" then return result("blocked", "no_pass") end
  if snap.pass.nextJob <= #snap.pass.jobs then return result("blocked", "jobs_remain", { amount = #snap.pass.jobs - snap.pass.nextJob + 1 }) end
  if snap.phase ~= "dock" or not c.nav:atDock() then return result("blocked", "not_at_dock", { station = snap.post }) end
  local failed = commit(c, { pass = journal.CLEAR })
  if failed then return failed end
  return ok("done")
end

function M.held(ctx, station)
  local c = open(ctx)
  if not c or not isInt(station) then return false end
  return holdAt(c, station) ~= nil
end

-- A local review at the dock is over for `stations` (a list of work posts the operator looked at; nil = every post): their
-- holds and miss counts are dropped, any other post stays held.
function M.clearHold(ctx, stations)
  local c, bad = open(ctx)
  if not c then return bad end
  local reviewed
  if stations ~= nil then
    if type(stations) ~= "table" or #stations == 0 then return result("error", "bad_args", { why = "stations" }) end
    reviewed = {}
    for _, s in ipairs(stations) do
      if not isInt(s) or s < 1 or s > c.cfg.stations then return result("error", "bad_station") end
      reviewed[s] = true
    end
  end
  local blocked = gate(c, true)
  if blocked then return blocked end
  local snap = c.j.snap
  if snap.productHold == nil and snap.productMisses == nil then return ok("none") end
  local docked = c.nav:verifyDock()
  if docked.kind ~= "ok" then return docked end
  local function kept(list)
    local out = {}
    for _, entry in ipairs(list or {}) do
      if reviewed ~= nil and not reviewed[entry.station] then out[#out + 1] = copy(entry) end
    end
    return out
  end
  local first = snap.productHold and snap.productHold[1]
  local patch = {}
  if snap.productHold ~= nil then
    local rest = kept(snap.productHold)
    patch.productHold = #rest > 0 and rest or journal.CLEAR
  end
  if snap.productMisses ~= nil then
    local rest = kept(snap.productMisses)
    patch.productMisses = #rest > 0 and rest or journal.CLEAR
  end
  local failed = commit(c, patch)
  if failed then return failed end
  return ok("cleared", { station = first and first.station or nil })
end

---------------------------------------------------------------------------------------------- the call

-- The supply slot of a milk or wool job in a fresh scan: a slot (never the fuel slot), or nil, a Result.
local function supplySlot(c, job, scan)
  local id = c.supplyId
  if type(id) ~= "string" then return nil, result("blocked", "fixture_fault", { station = job.station }) end
  if job.kind == "milk" then
    local total, single = 0, nil
    for slot = 1, scan.size do
      local item = scan.slots[slot]
      if slot ~= FUEL_SLOT and item and item.name == id and item.nbt == nil then
        total = total + item.count
        if item.count == 1 and not single then single = slot end
      end
    end
    if single then return single end
    if total > 0 then return nil, result("blocked", "supply_not_single", { itemId = id, station = job.station }) end
    return nil, result("wait", "need_items", { itemId = id, amount = 1, station = job.station })
  end
  -- shears: one with a durability point left that the scan shows; a tool whose wear is not shown is not trusted
  local most = 0
  for slot = 1, scan.size do
    local item = scan.slots[slot]
    if slot ~= FUEL_SLOT and item and item.name == id and item.count == 1 and item.damage and item.maxDamage then
      local left = item.maxDamage - item.damage
      if left >= 1 then return slot end
      if left > most then most = left end
    end
  end
  return nil, result("wait", "need_items", { itemId = id, amount = most, station = job.station })
end

-- The last look before the call: the slot still holds exactly the journaled stack (query detailed, nothing between it
-- and place()). Whether that query yields in real CC is the window nothing closes; the settlement then reads every
-- slot delta, and what it cannot explain holds the station.
local function slotIs(c, slot, want)
  local now = c.turtle.getItemDetail(slot, true)
  return type(now) == "table" and now.name == want.name and now.count == want.count and now.nbt == want.nbt
    and now.damage == want.damage and now.maxDamage == want.maxDamage
end

-- What the slot deltas of one product call say, from the saved baseline and the inventory now: { cls, cargo, ids,
-- toolChanged?, water }. cls = "none" (nothing happened), milked, sheared, tool_broke or unexpected. nil when the
-- inventory cannot be compared.
local function reading(c, action, after)
  local d = depot.slotDeltas(action.before, after)
  if not d then return nil end
  local kind, slot, before = action.job.kind, action.slot, action.before.slots[action.slot]
  local R = { cargo = 0, ids = {}, unexpected = false, water = false }
  local now = after.slots[slot]
  local toolHere = kind == "wool" and now ~= nil and now.name == c.supplyId and now.count == 1
  local debit = 0
  for s, gain in pairs(d.gain) do
    if gain.name == WATER_BUCKET then R.water, R.unexpected = true, true end
    if kind == "wool" and s == slot and toolHere then
      -- the tool is the tool (its components may show the wear): nothing arrived
    elseif s == FUEL_SLOT then
      R.unexpected = true
    elseif gain.nbt == nil and c.cargo[gain.name] then
      R.cargo = R.cargo + gain.count
      R.ids[gain.name] = true
    else
      R.unexpected = true
    end
  end
  for s, loss in pairs(d.loss) do
    if s ~= slot then
      R.unexpected = true
    elseif kind == "milk" then
      -- the baseline slot is one plain Empty Bucket (the journal holds the intent to that): its loss is the debit
      debit = 1
    end
  end
  if kind == "wool" then
    R.toolChanged = not toolHere or now.damage ~= before.damage or now.maxDamage ~= before.maxDamage or now.nbt ~= before.nbt
    -- qualified wear: the same tool with one durability point more (and the new components hash that comes with it),
    -- or none when unbreaking spares it (then nothing else changed). Anything else about a tool that is still there
    -- (a bigger jump, a repair, another maximum, new components without wear) is an unexplained mutation of it
    if toolHere then
      local wear = (now.damage or -1) - (before.damage or 0)
      -- CC reports `nbt` as a hash of the component patch, which holds the wear: one wear point changes it
      -- a baseline without its wear shown is unknown, never zero
      R.toolOdd = now.damage == nil or before.damage == nil or before.maxDamage == nil or (wear ~= 0 and wear ~= 1) or now.maxDamage ~= before.maxDamage
        or (wear == 0 and now.nbt ~= before.nbt)
    end
  end
  if R.unexpected then
    R.cls = "unexpected"
  elseif kind == "milk" then
    if debit == 1 and R.cargo == 1 then R.cls = "milked"
    elseif debit == 0 and R.cargo == 0 then R.cls = "none"
    else R.cls = "unexpected" end
  elseif not toolHere then
    R.cls = "tool_broke"
  elseif R.toolChanged or R.cargo > 0 then
    R.cls = "sheared"
  else
    R.cls = "none"
  end
  return R
end

-- The fixture's reading of an effect, as a plain table, or nil when it cannot answer: shape, then agreement with ours.
local function fixtureReading(c, action, after, R)
  return ask(function()
    local raw = c.fixture.productDelta(copy(action.job), action.slot, depot.plainScan(action.before), depot.plainScan(after))
    if type(raw) ~= "table" then return nil end
    for key in pairs(raw) do
      if not OUTCOME_KEYS[key] then return nil end
    end
    if not sameJob(raw.job, action.job) or type(raw.uncertain) ~= "boolean" then return nil end
    -- the same reading as the slot deltas', strictly (a code, a cargo or a tool change of another kind never equals ours)
    local tool, wantTool = raw.toolChanged, R.toolChanged
    if tool == nil then tool = false end
    if wantTool == nil then wantTool = false end
    if raw.code ~= R.cls or raw.cargoGained ~= R.cargo or tool ~= wantTool then return nil end
    return { uncertain = raw.uncertain }
  end)
end

local function outcomeOf(action, code, R, uncertain)
  local out = { job = copy(action.job), code = code, cargoGained = R and R.cargo or 0, uncertain = uncertain }
  if action.job.kind == "wool" then out.toolChanged = R and R.toolChanged or false end
  return out
end

local function onlyId(ids)
  local found
  for id in pairs(ids) do
    if found then return nil end
    found = id
  end
  return found
end

-- Judges one product call from the inventory now. live: the call was made by this run (a miss counts), else recovery
-- (no effect only means nothing is known to have happened). guard: the Result of a refusal that stopped the call.
-- Returns the patch pieces: Result, outcome, hold code | nil.
local function judge(c, action, after, live, guard)
  local R = reading(c, action, after)
  if not R then return nil end
  local station, job = action.station, action.job
  if R.cls == "unexpected" then
    local code = R.water and "water_bucket" or "unexpected_change"
    return result("blocked", code, { station = station, itemId = R.water and WATER_BUCKET or nil }),
      outcomeOf(action, "held", R, true), { code }
  end
  if R.cls == "none" then
    if guard then return guard, outcomeOf(action, "unspent", nil, false), nil end
    if not live then return ok("unspent", { station = station, amount = 0 }), outcomeOf(action, "unspent", nil, false), nil end
    local had = entryAt(c.j.snap.productMisses, station)
    local count = (had and had.count or 0) + 1
    local out = outcomeOf(action, "miss", R, false)
    if count >= M.MISS_LIMIT then
      return result("blocked", "repeated_miss", { station = station, amount = count }), out, { "repeated_miss" }, count
    end
    return result("wait", "station_miss", { station = station, amount = count }), out, nil, count
  end
  local answer = fixtureReading(c, action, after, R)
  local detail = { station = station, amount = R.cargo, itemId = onlyId(R.ids) }
  if R.toolOdd then
    -- an unexplained change of the tool is its own uncertain outcome and its own hold, whatever the fixture could say;
    -- a fixture that could not answer adds its own hold beside it
    local out = outcomeOf(action, "shear_uncertain", R, true)
    return result("blocked", "shear_uncertain", detail), out, answer and { "tool_uncertain" } or { "fixture_fault", "tool_uncertain" }
  end
  if not answer then return result("blocked", "fixture_fault", { station = station }), outcomeOf(action, "held", R, true), { "fixture_fault" } end
  local out = outcomeOf(action, R.cls, R, answer.uncertain)
  if answer.uncertain then
    return result("blocked", job.kind == "milk" and "milk_uncertain" or "shear_uncertain", detail), out, nil
  end
  return ok(R.cls, detail), out, nil
end

-- Reads the inventory (after the drain) and settles the saved product intent in one write: the job is consumed, the
-- hold, the miss count and the outcome follow what is known. Returns Result, outcome | nil.
local function settle(c, live, guard)
  local snap = c.j.snap
  local action = copy(snap.action)
  local after, unreadable = depot.readScan(c.ctx)
  if not after then return unreadable, nil end
  local r, out, holds, misses = judge(c, action, after, live, guard)
  if not r then return result("blocked", "inventory_unreadable"), nil end
  local station = action.station
  local patch = { action = journal.CLEAR, pass = advanced(snap.pass), productLast = out }
  if snap.reanchored then
    patch.reanchored = journal.CLEAR
    patch.phase = "dock"
  end
  if holds ~= nil then
    patch.productHold = withHolds(snap.productHold, station, holds)
    local detail = copy(r.detail) or {}
    detail.outcome = copy(out)
    patch.lastResult = { kind = r.kind, code = r.code, detail = detail }
  end
  -- the count of misses in a row: one more, or gone with a hold or any call that did something
  local count
  if misses and holds == nil then count = misses end
  if misses or out.code ~= "unspent" then
    local had = entryAt(snap.productMisses, station)
    if count or had then
      patch.productMisses = withEntry(snap.productMisses, station, count and { station = station, count = count } or nil)
      if patch.productMisses == nil then patch.productMisses = journal.CLEAR end
    end
  end
  local failed = commit(c, patch)
  if failed then return failed, out end
  return r, out
end

local function runEggs(c, job)
  local snap = c.j.snap
  local r = depot.checkCollector(c.ctx)
  local code
  if r.kind == "ok" then code = "checked" elseif r.kind == "wait" then code = "full" else return r, nil end
  local out = { job = copy(job), code = code, cargoGained = 0, uncertain = false }
  local failed = commit(c, { pass = advanced(snap.pass), productLast = out })
  if failed then return failed, nil end
  if r.kind == "ok" then return ok("checked"), out end
  return r, out
end

function M.run(ctx, rawJob)
  local c, bad = open(ctx)
  if not c then return bad, nil end
  local job = readJob(c, rawJob)
  if not job then return result("error", "bad_job"), nil end
  local blocked = gate(c)
  if blocked then return blocked, nil end
  local j, snap = c.j, c.j.snap
  if snap.inputHold ~= nil and job.kind ~= "eggs" then
    return result("blocked", "input_hold", { slots = copy(snap.inputHold.slots) }), nil
  end
  local pass, refusal = cursor(c, job)
  if not pass then return refusal, nil end
  -- the saved cursor is not a qualification: the fixture must still allow this job now
  local allowed = fixtureJobs(c)
  if not allowed then return result("blocked", "fixture_fault", { station = job.station }), nil end
  local listed = false
  for _, candidate in ipairs(allowed) do
    if sameJob(candidate, job) then listed = true end
  end
  if not listed then return result("blocked", "job_not_allowed", { station = job.station }), nil end
  if job.kind == "eggs" then return runEggs(c, job) end
  local station = job.station
  if holdAt(c, station) then return result("blocked", "product_hold", { station = station }), nil end
  if herdBlocked(c, job) then return result("blocked", "herd_hold", { station = station }), nil end
  if snap.phase ~= "outbound" and snap.phase ~= "work" then return result("blocked", "bad_phase", { station = station }), nil end
  local face = c.nav:verifyFace(station)
  if face.kind ~= "ok" then return face, nil end
  local scan, unreadable = depot.readScan(ctx)
  if not scan then return unreadable, nil end
  local slot, missing = supplySlot(c, job, scan)
  if not slot then return missing, nil end
  local fits = ask(c.fixture.productFits, copy(job), depot.plainScan(scan))
  if fits == false then return result("wait", "inventory_full", { station = station }), nil end
  if fits ~= true then return result("blocked", "fixture_fault", { station = station }), nil end

  -- the intent: nothing else is saved before it
  local nextPass = copy(pass)
  nextPass.post = station
  local action = { kind = "product", station = station, job = copy(job), slot = slot, before = depot.plainScan(scan) }
  local failed = commit(c, { phase = "work", action = action, pass = nextPass })
  if failed then return failed, nil end
  -- the last look before the call: the face again, then (non-yielding) the slot and the one place
  local chosen = ask(c.turtle.getSelectedSlot)
  local guard
  local again = c.nav:verifyFace(station)
  if again.kind ~= "ok" then
    guard = again
  else
    local want = scan.slots[slot]
    local called = false
    local ran, err = pcall(function()
      c.turtle.select(slot)
      if slotIs(c, slot, want) then
        called = true
        c.turtle.place()
      end
    end)
    if not ran and err == TERMINATED then error(err, 0) end
    if not called then guard = result("blocked", "inventory_changed", { itemId = want.name, station = station }) end
  end
  if isInt(chosen) then ask(c.turtle.select, chosen) end
  return settle(c, true, guard)
end

-- A restart ends every saved product intent: it is settled from the live inventory (drained first), never replayed.
function M.recover(ctx)
  local c, bad = open(ctx)
  if not c then return bad, nil end
  if c.j:latched() then return saveFailed(c.j), nil end
  local action = c.j.snap.action
  if action == nil then return ok("none"), nil end
  if action.kind ~= "product" then return result("blocked", "action_foreign", { station = action.station }), nil end
  return settle(c, false, nil)
end

return M
