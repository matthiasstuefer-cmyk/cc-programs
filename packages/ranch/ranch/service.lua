-- ranch.service: the one worker of the ranch turtle. It owns the order of everything the other modules do and nothing
-- they decide: dock preflight -> outbound -> saved actions -> return -> delivery, one breeding pass or one product pass at
-- a time, one actionable timer, and the single view the board and the presence channel show.
--
--   service.new(ctx, hooks) -> Service | nil, why     Ctx = { cfg, species, fixture, route, journal, nav, deps }
--   s:run() -> "setup" | "reload" | nil               the worker; "setup" = eligible local reconfiguration, "reload" = Retry after
--                                                     a latched save failure, nil = closed (or the event source ended)
--   s:close()                                         stop at the next safe point; the timer is cancelled on any exit
--   s:onPeripheral(event, side) -> boolean            "peripheral" / "peripheral_detach": invalidates a core, queues a wake
--                                                     for the wait that cares and does nothing else (true when it matters)
-- Hooks (all supplied by the program around the worker; the service never draws, never reads a key):
--   show(view)                      one call per actual change of the view
--   startTimer(seconds) -> id       cancelTimer(id); a timer event with any other id is ignored
--   pullEvent() -> event, ...       blocks; nil ends the worker. Events used: "timer" id, "turtle_inventory" (a dock stock wake
--                                   only while a dock stock wait is on), "peripheral" / "peripheral_detach" side. Anything else is
--                                   a nudge: the request queue is looked at again.
--   takeRequest() -> Request | nil  Request = "breed" | "pause" | "resume" | "retry" | "recover" | "setup" (queued by board
--                                   callbacks; the service drains it at safe yields and keeps what it cannot use yet)
--   confirmHerd(view, purpose) -> LocalCheck | nil     purpose = "breed" | "recover"; nil = the operator cancelled
--   recoverPose(view, dock) -> Pose | nil, boolean?    the dock-relative pose the operator read, and whether it is a re-anchor
--   confirmProductReview(view) -> boolean | integer[]  the held product posts the operator reviewed: true = all of them, a list = only
--                                   those posts (view.productHold / view.productMisses name the held ones)
-- View = { phase, state, code, species, station, stations, products, censusOn, pickupOn, productHold?, productMisses?, lastResult?, nextProductMs?, nextBreedMs?,
--   counts?, surplus?, fuel?, floor?, supplies?, cores?, detail?, paused }, built from the saved snapshot and what the worker last learned: state = "ok" | "busy"
--   | "wait" | "error" | "off" (the plan's status table), code the plain reason (idle, outbound, feeding, milking, shearing,
--   checking, returning, delivering, paused, route_blocked, ... or a Result code), supplies = { feed, buckets, shears } counts
--   aboard (read at the dock), floor = the fuel the farthest post of the module needs, detail = the facts of the Result behind it.
--
-- What the worker derives from the saved snapshot, never from memory: after any restart it settles the intent (by the slot
-- deltas), ends a saved pair, resumes a product pass at its cursor or walks home, and only then looks at the clock. A product
-- deadline is saved when a pass completes ("from completion", an egg check included): an overdue one runs one pass, never a
-- catch-up. Waiting for the operator (a local breeding check, a recovery) needs no poll; a persistent route blocker retries
-- every 10 seconds or on local Retry; a dock stock or topology blocker retries on Retry, a relevant event or after the
-- product interval. Irrelevant events cause no read, write, scan or redraw.
local util = require("turtle_lib.util")
local stream = require("turtle_lib.state_stream")
local route = require("ranch.route")
local journal = require("ranch.journal")
local depot = require("ranch.depot")
local breed = require("ranch.breed")
local products = require("ranch.products")
local cores = require("ranch.cores")
local config = require("ranch.config")

local copy, isInt = util.copy, util.isInt
local TERMINATED = stream.TERMINATED

local M = {}

M.RETRY_MS = 10000 -- a route blocker's retry
M.REQUESTS = { breed = true, pause = true, resume = true, retry = true, recover = true, setup = true }
M.SPIN_LIMIT = 500 -- cycles in a row with no wait and no world call: a bug, never a loop that hangs the turtle

local HOOKS = { "show", "startTimer", "cancelTimer", "pullEvent", "takeRequest", "confirmHerd", "recoverPose",
  "confirmProductReview" }
local DETAIL_KEYS = { station = true, side = true, itemId = true, expectedId = true, amount = true, birthObserved = true,
  reason = true, why = true }
-- results that need the operator to look at the module before it works again
local ERRORS = {
  pose_unknown = true, unknown_pose = true, pending_invalid = true, pending_recovery = true, save_failed = true,
  bad_state = true, fixture_changed = true, bad_ctx = true, bad_clock = true, feed_uncertain = true, milk_uncertain = true,
  shear_uncertain = true, pickup_uncertain = true, delivery_unconfirmed = true, unexpected_change = true, water_bucket = true,
  fixture_fault = true, repeated_miss = true, pickup_unexpected = true, tool_uncertain = true, input_hold = true,
}

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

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

-- The bounded facts of a Result as the snapshot keeps them: whitelisted scalar fields, the one or two candidate poses of an
-- ambiguous move, and the small outcome summaries of the two feeds.
local function bounded(r)
  local out = { kind = r.kind, code = r.code }
  local detail = type(r.detail) == "table" and r.detail or nil
  if detail then
    local keep = {}
    for key, value in pairs(detail) do
      if DETAIL_KEYS[key] and (type(value) == "number" or type(value) == "boolean"
        or (type(value) == "string" and #value <= 100)) then
        keep[key] = value
      end
    end
    if type(detail.candidates) == "table" and #detail.candidates <= 2 then
      keep.candidates = {}
      for i, p in ipairs(detail.candidates) do keep.candidates[i] = { x = p.x, y = p.y, z = p.z, f = p.f } end
    end
    for _, key in ipairs({ "a", "b" }) do
      local o = detail[key]
      if type(o) == "table" then
        keep[key] = { station = o.station, spent = o.spent, accepted = o.accepted, uncertain = o.uncertain }
      end
    end
    if next(keep) ~= nil then out.detail = keep end
  end
  return out
end

local Service = {}
Service.__index = Service

function M.new(ctx, hooks)
  if type(ctx) ~= "table" or type(hooks) ~= "table" then return nil, "service: ctx and hooks are required" end
  for _, name in ipairs(HOOKS) do
    if type(hooks[name]) ~= "function" then return nil, "service: hooks." .. name .. " is required" end
  end
  local cfg, j, nv, deps = ctx.cfg, ctx.journal, ctx.nav, ctx.deps
  if type(cfg) ~= "table" or type(ctx.species) ~= "table" or type(ctx.fixture) ~= "table" or type(ctx.route) ~= "table"
    or type(j) ~= "table" or type(j.snap) ~= "table" or type(nv) ~= "table" or type(deps) ~= "table"
    or type(deps.turtle) ~= "table" or type(deps.peripheral) ~= "table" or type(deps.nowMs) ~= "function" then
    return nil, "service: a full ctx is required"
  end
  local core, why = cores.new(ctx)
  if not core then return nil, "service: " .. tostring(why and why.code) end
  local self = setmetatable({
    ctx = ctx, cfg = cfg, j = j, nav = nv, deps = deps, hooks = hooks, cores = core, rt = ctx.route,
    want = {}, wakes = {}, spins = 0, deliverDue = true,
  }, Service)
  -- the dock staging (ranch.depot) asks between its settled commands whether the worker may go on
  ctx.between = function() return self:checkpoint() end
  -- the first journaled turn with a known pose lets a core show its methods
  local before = deps.onTurn
  deps.onTurn = function()
    core:onTurn()
    if type(before) == "function" then before() end
  end
  return self
end

---------------------------------------------------------------------------------------------- small helpers

local function call(self, name, ...)
  local ok, a, b = pcall(self.hooks[name], ...)
  if not ok then
    if a == TERMINATED then error(a, 0) end
    return nil
  end
  return a, b
end

function Service:now()
  local ok, now = pcall(self.deps.nowMs)
  if not ok then
    if now == TERMINATED then error(now, 0) end
    return nil
  end
  if isInt(now) and now >= 0 and now <= config.SAFE then return now end
end

function Service:latched()
  return self.j:latched()
end

-- Commits a patch; true when it was saved.
function Service:commit(patch)
  self.spins = 0
  local r = self.j:commit(patch)
  return r.kind == "ok", r
end

function Service:setPhase(phase)
  if self.j.snap.phase == phase then return true end
  return self:commit({ phase = phase })
end

-- Saves the bounded facts of a Result as the last result (informational: a failure shows as the latch at the next gate).
function Service:record(r)
  if type(r) ~= "table" or type(r.kind) ~= "string" then return end
  self:commit({ lastResult = bounded(r) })
end

---------------------------------------------------------------------------------------------- the view

-- The farthest post the module is going to: the saved pass's, else the module's own.
function Service:farthest()
  local pass = self.j.snap.pass
  if pass and pass.kind == "product" and isInt(pass.farthestPost) then return pass.farthestPost end
  return self.cfg.stations
end

function Service:readSupplies()
  local scan = depot.readScan(self.ctx)
  if not scan then return end
  local feed, buckets, shears = 0, 0, 0
  for _, item in pairs(scan.slots) do
    if item.name == self.ctx.species.feedId and item.nbt == nil then feed = feed + item.count end
    if item.name == "minecraft:bucket" then buckets = buckets + item.count end
    if item.name == "minecraft:shears" then shears = shears + item.count end
  end
  self.supplies = { feed = feed, buckets = buckets, shears = shears }
end

function Service:view()
  local snap, st = self.j.snap, self.st or { state = "busy", code = "starting" }
  local state, code = st.state, st.code
  if snap.paused and state ~= "error" then state, code = "off", "paused" end
  local view = {
    phase = st.phase or snap.phase, state = state, code = code, species = self.cfg.species, station = snap.post,
    lastResult = snap.lastResult and copy(snap.lastResult) or nil,
    nextProductMs = snap.nextProductMs, nextBreedMs = snap.nextBreedMs,
    counts = self.counts and copy(self.counts) or nil, supplies = self.supplies and copy(self.supplies) or nil,
    cores = self.cores:status(), detail = st.detail and copy(st.detail) or nil, paused = snap.paused == true,
    stations = self.cfg.stations, products = self.cfg.products, censusOn = self.cfg.coreCensus == true,
    pickupOn = self.cfg.corePickup == true, productHold = snap.productHold and copy(snap.productHold) or nil,
    productMisses = snap.productMisses and copy(snap.productMisses) or nil,
  }
  if self.counts then view.surplus = cores.surplus(self.counts, self.cfg.keepAdults) end
  local ok, fuel = pcall(self.deps.turtle.getFuelLevel)
  if not ok and fuel == TERMINATED then error(fuel, 0) end
  if ok and (isInt(fuel) or fuel == "unlimited") then view.fuel = fuel end
  -- a module that never leaves the dock needs no fuel floor
  local farthest = self:farthest()
  view.floor = farthest > 0 and route.fuelFloor(farthest, self.cfg.fuelMargin) or nil
  return view
end

function Service:publish()
  local view = self:view()
  if self.lastView and deepEqual(view, self.lastView) then return end
  self.lastView = view
  call(self, "show", copy(view))
end

function Service:status(state, code, detail, phase)
  self.st = { state = state, code = code, detail = detail and copy(detail) or nil, phase = phase }
  self:publish()
end

-- The status of a Result.
function Service:statusOf(r)
  local state = r.kind
  if r.kind == "blocked" then state = ERRORS[r.code] and "error" or "wait" end
  if r.kind == "ok" then
    self:status("ok", r.code or "idle", r.detail)
  else
    self:status(state, r.code, r.detail)
  end
end

---------------------------------------------------------------------------------------------- timers and requests

function Service:cancelTimer()
  local timer = self.timer
  if timer then
    self.timer = nil
    call(self, "cancelTimer", timer.id)
  end
end

-- One timer at most, keyed by its absolute deadline: asking again for the same deadline leaves it armed.
function Service:armTimer(due)
  local timer = self.timer
  if due == nil then
    self:cancelTimer()
    return
  end
  if timer and timer.due == due then return end
  self:cancelTimer()
  local now = self:now()
  if not now then return end
  local ms = math.max(0, due - now)
  local id = call(self, "startTimer", ms / 1000)
  if id ~= nil then self.timer = { id = id, due = due } end
end

-- Drains the request queue at a safe yield. Pause and Resume take effect here; Retry is a flag; the rest wait for the gate
-- that can use them.
function Service:poll()
  while true do
    local r = call(self, "takeRequest")
    if r == nil then return end
    if r == "pause" then
      self.wakes.request = true
      if not self.j.snap.paused then self:commit({ paused = true }) end
      -- an unused confirmation is gone with the pause
      self:cancelPermit()
      self.want.breed = nil
    elseif r == "resume" then
      self.wakes.request = true
      if self.j.snap.paused then self:commit({ paused = false }) end
    elseif r == "retry" then
      self.retried = true
    elseif M.REQUESTS[r] then
      self.want[r] = true
    end
  end
end

function Service:cancelPermit()
  local permit = self.permit
  if permit then
    self.permit = nil
    breed.cancel(self.ctx, permit)
  end
end

-- Queues a wake only (a peripheral came or went at `side`); no world is touched.
function Service:onPeripheral(event, side)
  if event ~= "peripheral" and event ~= "peripheral_detach" then return false end
  local cfg, relevant = self.cfg, false
  if side == "left" or side == "right" then
    self.cores:invalidate(side)
    if cfg.coreCensus or cfg.corePickup then
      self.wakes.cores = true
      relevant = true
    end
  end
  if side == "bottom" or (side == "back" and cfg.feedInput) or (side == "right" and cfg.collector == "right") then
    self.wakes.topology = true
    relevant = true
  end
  return relevant
end

-- Blocks until something this wait cares about happens: returns "timer", "retry", "request", "stock", "topology", "cores" or
-- "closed". spec = { due?, stock?, topology?, cores?, accept? = { recover = true, ... } }.
function Service:wait(spec)
  self.spins = 0
  self.wakes.request = nil
  self:armTimer(spec.due)
  while true do
    if self.closed then return "closed" end
    self:poll()
    if self.retried then
      self.retried = false
      return "retry"
    end
    if self.wakes.request then
      self.wakes.request = nil
      return "request"
    end
    for _, req in ipairs({ "recover", "setup", "breed" }) do
      if self.want[req] and spec.accept and spec.accept[req] then return "request" end
    end
    if spec.topology and self.wakes.topology then
      self.wakes.topology = nil
      return "topology"
    end
    if spec.stock and self.wakes.stock then
      self.wakes.stock = nil
      return "stock"
    end
    if spec.cores and self.wakes.cores then
      self.wakes.cores = nil
      return "cores"
    end
    local event, a = self.hooks.pullEvent()
    if event == nil then
      self.closed = true
      return "closed"
    end
    if event == "timer" then
      if self.timer and a == self.timer.id then
        self.timer = nil
        return "timer"
      end
    elseif event == "turtle_inventory" then
      if spec.stock then return "stock" end
    elseif event == "peripheral" or event == "peripheral_detach" then
      self:onPeripheral(event, a)
    end
  end
end

---------------------------------------------------------------------------------------------- travel

-- Walks the compiled leg to `post` facing `facing`. Returns "arrived", or "paused" / "latched" / "closed" at a safe point, or
-- "blocked", Result when a step is refused (the step is held by nav and offered again by the next call). opts.window: a breeding
-- pass bound for the second breeder asks for the pairing window before each step.
function Service:travel(post, facing, opts)
  local j, nv = self.j, self.nav
  local snap = j.snap
  local steps = route.leg(self.rt, snap.post, snap.pose.f, post, facing)
  if not steps then return "blocked", result("error", "bad_state", { why = "no leg" }) end
  if #steps == 0 then return "arrived" end
  if post ~= snap.post then
    if not self:setPhase(post > snap.post and "outbound" or "returning") then return "latched" end
  end
  for _, step in ipairs(steps) do
    local stop = self:checkpoint()
    if stop then return stop end
    if opts and opts.window then
      local w = breed.checkWindow(self.ctx)
      if w.kind ~= "ok" then return "blocked", w, true end
    end
    local outbound = step.op == "forward" and step.post > j.snap.post
    local r = nv:step(step, outbound, self.cfg.fuelMargin)
    if r.kind ~= "ok" then
      if r.code == "save_failed" then return "latched" end
      return "blocked", r
    end
  end
  return "arrived"
end

-- Poll the queue at a safe yield: "paused", "latched", "closed" or nil.
function Service:checkpoint()
  self.spins = 0
  if self.closed then return "closed" end
  self:poll()
  if self.j:latched() then return "latched" end
  if self.j.snap.paused then return "paused" end
end

-- A blocked travel step takes precedence: the pose stays, the status names the post, and the same step is offered again after
-- 10 seconds or on local Retry.
function Service:routeBlocked(r)
  local detail = copy(r.detail or {})
  detail.reason = r.code
  self:status("wait", "route_blocked", detail)
  self:wait({ due = (self:now() or 0) + M.RETRY_MS })
end

---------------------------------------------------------------------------------------------- gates

function Service:latchedGate()
  if not self.latchSeen then
    self.latchSeen = true
    self.retried = false
  end
  self:status("error", "save_failed", { why = self.j.faultWhy })
  if self:wait({}) == "retry" then return "reload" end
  return "again"
end

-- The pose is unknown or an interrupted move or turn is undecided.
function Service:poseGate()
  local j = self.j
  if not self.poseTried or self.retried then
    self.retried = false
    self.poseTried = true
    local r = j:recoverPose()
    if r.kind == "ok" then
      self.poseTried = false
      return "again"
    end
    if r.code == "save_failed" then return "again" end
    self.poseResult = r
  end
  local r = self.poseResult
  local detail = r and r.detail
  self:status("error", r and r.code == "pending_invalid" and "pending_invalid" or "pose_unknown", detail)
  if self.want.recover then
    self.want.recover = nil
    local pose, reanchor = call(self, "recoverPose", self:view(), copy(self.cfg.dock))
    if pose ~= nil then
      local c = j:confirmPose(pose, reanchor == true)
      if c.kind == "ok" then
        self.poseTried, self.poseResult = false, nil
        return "again"
      end
      if c.code == "save_failed" then return "again" end
      self.poseResult = c
      self:status("error", c.code == "recover_first" and "pose_unknown" or c.code, c.detail)
    end
  end
  self:wait({ accept = { recover = true } })
  return "again"
end

-- A saved intent is settled from the live inventory before anything else is looked at.
function Service:reconcile()
  local j = self.j
  local action = j.snap.action
  local kind = action.kind
  local r
  if kind == "dock" then
    if action.unconfirmed then
      self:status("error", "delivery_unconfirmed", { itemId = action.id })
      if self.want.recover then
        self.want.recover = nil
        local cleared = depot.clearUnconfirmed(self.ctx)
        self:record(cleared)
        self.supplies = nil
        return "again"
      end
      self:wait({ accept = { recover = true } })
      return "again"
    end
    r = depot.recover(self.ctx)
  elseif kind == "feed" then
    r = breed.recover(self.ctx)
    self.counts = nil
  elseif kind == "product" then
    r = products.recover(self.ctx)
  elseif kind == "pickup" then
    r = self.cores:recover()
  else
    self:status("error", "bad_state", { why = "unknown action " .. tostring(kind) })
    self:wait({})
    return "again"
  end
  if j:latched() then return "again" end
  if j.snap.action ~= nil then
    -- the intent stays (the inventory or the core cannot be read yet): nothing else happens until it settles
    self:statusOf(r)
    self:wait({ due = (self:now() or 0) + M.RETRY_MS })
    return "again"
  end
  self:record(r)
  self:statusOf(r)
  self.deliverDue = true
  self.supplies = nil
  return "again"
end

-- Back to the dock along the compiled aisle, one journaled step at a time.
function Service:goHome()
  self:status("busy", "returning")
  local res, r = self:travel(0, 0)
  if res == "blocked" then
    self:routeBlocked(r)
  elseif res == "paused" then
    self:status("off", "paused")
    self:wait({})
  end
  return "again"
end

local function away(snap)
  return snap.post ~= 0 or snap.pose.f ~= 0
end

-- A saved pass (or a position off the dock) is finished or abandoned before any new work.
function Service:continuePass()
  local j = self.j
  local snap = j.snap
  local pass = snap.pass
  if snap.paused then
    self:status("off", "paused", { station = snap.post })
    self:wait({ accept = { recover = false } })
    return "again"
  end
  if pass and pass.kind == "breed" then return self:finishBreed() end
  if pass and pass.kind == "product" then
    if pass.cancelled then
      -- a dock re-anchor cancelled the visits not yet performed (saved with the confirmation): only the cursor moves
      local job = pass.jobs[pass.nextJob]
      if job then
        products.skip(self.ctx, job)
        return "again"
      end
    end
    return self:continueProduct()
  end
  if away(snap) then return self:goHome() end
  return nil
end

function Service:finishBreed()
  local j = self.j
  local pass = j.snap.pass
  self:cancelPermit()
  if pass.pair and pass.pair.stage ~= "ended" then
    local r = breed.recover(self.ctx)
    if j:latched() then return "again" end
    if j.snap.action ~= nil or r.code == "inventory_unreadable" then
      self:statusOf(r)
      self:wait({ due = (self:now() or 0) + M.RETRY_MS })
    end
    return "again"
  end
  if away(j.snap) then return self:goHome() end
  if not self:setPhase("dock") then return "again" end
  if pass.pair == nil then
    -- a pass with no pair has nothing to report
    if self:commit({ pass = journal.CLEAR }) then self:afterPass() end
    return "again"
  end
  local r = breed.complete(self.ctx)
  if j:latched() then return "again" end
  if r.kind == "ok" or j.snap.pass == nil then
    self:afterPass()
    self:statusOf(r)
  else
    self:statusOf(r)
    self:wait({ due = (self:now() or 0) + M.RETRY_MS })
  end
  return "again"
end

function Service:afterPass()
  self.censused = false
  self.deliverDue = true
  self.supplies = nil
  self.staged = false
  self.hold = nil
  self.retried = false
end

-- The remaining jobs of a saved product pass, resumed at their cursor.
function Service:continueProduct()
  local j = self.j
  local snap = j.snap
  local pass = snap.pass
  local job = pass.jobs[pass.nextJob]
  -- at the dock a resumed pass is staged again (fuel, supplies, receivers) before it leaves
  if job ~= nil and snap.post == 0 and not self.staged then
    if not self:setPhase("dock") then return "again" end
    local remaining = {}
    for i = pass.nextJob, #pass.jobs do remaining[#remaining + 1] = copy(pass.jobs[i]) end
    local need = products.need(self.ctx, remaining)
    if not need then
      self:status("wait", "fixture_fault")
      self:wait({ due = (self:now() or 0) + M.RETRY_MS })
      return "again"
    end
    local r = depot.preflight(self.ctx, need)
    if j:latched() or r.code == "interrupted" then return "again" end
    if r.kind ~= "ok" then
      self:statusOf(r)
      self:wait({ due = (self:now() or 0) + (self.cfg.productSeconds * 1000), stock = true, topology = true })
      return "again"
    end
    self.staged = true
    self:readSupplies()
  end
  -- optional pickup at the post of a wool job already consumed (a restart between the two, the last job included)
  local prev = pass.jobs[pass.nextJob - 1]
  if not pass.cancelled and prev and prev.kind == "wool" and prev.station == snap.post and snap.post >= 1
    and snap.pose.f == route.WORK_FACING and self.visited ~= pass.nextJob .. ":" .. prev.station then
    self.visited = pass.nextJob .. ":" .. prev.station
    self:pickupVisit(prev.station, pass)
    return "again"
  end
  if job == nil then
    if away(snap) then return self:goHome() end
    return self:finishProduct()
  end
  local facing = job.station == 0 and 0 or self.rt.workFacing
  local res, r = self:travel(job.station, facing)
  if res == "blocked" then
    -- a blocked step (low fuel on the way out included) is held and offered again after 10 seconds or on Retry
    self:routeBlocked(r)
    return "again"
  end
  if res ~= "arrived" then return "again" end
  self:runJob(job, pass.nextJob)
  return "again"
end

function Service:runJob(job, index)
  local j = self.j
  local code = job.kind == "milk" and "milking" or job.kind == "wool" and "shearing" or "checking"
  self:status("busy", code, { station = job.station })
  local r = products.run(self.ctx, job)
  if j:latched() then return end
  local snap = j.snap
  if snap.action ~= nil then
    -- the call's effect could not be read yet: the action gate settles it
    return
  end
  local pass = snap.pass
  local consumed = pass and pass.nextJob and pass.nextJob > index
  if not consumed then
    if r.code == "paused" then return end
    -- a job refused before any call is given up for this pass; the next due opportunity looks again
    products.skip(self.ctx, job)
  end
  if j:latched() then return end
  self:record(r)
  self:statusOf(r)
  if r.kind ~= "ok" then self.passNote = r end
  self.deliverDue = true
  if job.kind == "wool" and consumed then
    self.visited = index + 1 .. ":" .. job.station
    self:pickupVisit(job.station, j.snap.pass)
  end
end

-- The Weak core's pickup at the post of the job just done: at most the visit's two calls, each only when the core says so.
function Service:pickupVisit(station, pass)
  if not self.cfg.corePickup or self.j:latched() then return end
  local farthest = station
  for i = pass.nextJob, #pass.jobs do
    if pass.jobs[i].station > farthest then farthest = pass.jobs[i].station end
  end
  local remaining = 2 * math.max(0, farthest - station)
  for _ = 1, journal.MAX_PICKUP_CALLS + 1 do
    if self:checkpoint() then return end
    self:status("busy", "picking_up", { station = station })
    local r = self.cores:pickup(station, remaining)
    if self.j:latched() or self.j.snap.action ~= nil then return end
    if r.code == "pickup_cooldown" and r.detail and isInt(r.detail.amount) and r.detail.amount <= 2000 then
      -- one call per second: a wait inside the visit, not a poll
      self:wait({ due = (self:now() or 0) + r.detail.amount })
    elseif r.kind == "ok" and r.code == "picked_up" then
      self:record(r)
    else
      if r.kind ~= "ok" or r.code == "pickup_off" then self:statusOf(r) end
      return
    end
  end
end

-- All jobs of the product pass are consumed and the turtle is at the dock: what is aboard goes to the receiver first, then
-- the deadline is saved from this completion, in the same write that clears the pass.
function Service:finishProduct()
  local j = self.j
  if not self:setPhase("dock") then return "again" end
  local clear, why = self:deliverAll()
  if j:latched() then return "again" end
  if type(why) == "string" then return "again" end
  -- a pass of collector checks alone made no cargo: the old cargo's blocked delivery (it retries by itself) does not hold it
  local checksOnly = true
  for _, job in ipairs(j.snap.pass.jobs) do
    if job.kind ~= "eggs" then checksOnly = false end
  end
  local oldCargoBlocked = false
  if not clear and checksOnly and j.snap.action == nil then
    oldCargoBlocked = true
    clear = true
  elseif not clear then
    -- the receiver cannot take it yet: the pass stays open and the delivery is tried again on stock, topology, Retry or later
    self.deliverBlocked = true
    -- an unconfirmed delivery is cleared by a local Recover, which the action gate then takes
    self:wait({ due = (self:now() or 0) + self.cfg.productSeconds * 1000, stock = true, topology = true,
      accept = { recover = j.snap.action ~= nil } })
    return "again"
  end
  self.deliverBlocked = oldCargoBlocked
  local now = self:now()
  if not now then
    self:status("error", "bad_clock")
    self:wait({ due = nil })
    return "again"
  end
  local patch = { pass = journal.CLEAR, nextProductMs = math.min(config.SAFE, now + self.cfg.productSeconds * 1000) }
  local ok = self:commit(patch)
  if not ok then return "again" end
  self.staged, self.visited = false, nil
  self:afterPass()
  self.deliverDue = oldCargoBlocked
  self:readSupplies()
  -- an actionable result of the pass (a full collector, a refused face) stays the status until the next pass
  if self.passNote then self:statusOf(self.passNote) else self:status("ok", "idle") end
  return "again"
end

---------------------------------------------------------------------------------------------- dock work

-- Everything aboard that is cargo goes to the fixed receiver, one slot at a time. true when nothing is left to send.
-- The wait of a full collector, while its pass result is the news: from this run's pass or from the saved snapshot.
function Service:standing()
  local pn = self.passNote
  if pn and pn.kind == "wait" and pn.code == "collector_full" then return pn end
  local snap = self.j.snap
  local last = snap.lastResult
  if last and last.kind == "wait" and last.code == "collector_full" and snap.productLast
    and snap.productLast.code == "full" and snap.nextProductMs ~= nil then
    return last
  end
end

function Service:deliverAll()
  local j = self.j
  local total, itemId = 0, nil
  for _ = 1, 64 do
    local stop = self:checkpoint()
    if stop then return false, stop end
    local r, sent = depot.deliver(self.ctx)
    if j:latched() then return false end
    if r.kind == "ok" then
      if sent == 0 then
        if total > 0 then
          self:record(result("ok", "delivered", { amount = total, itemId = itemId }))
          self:status("ok", "idle")
        end
        return true
      end
      if total == 0 then self:status("busy", "delivering", nil, "delivering") end
      total = total + sent
      itemId = r.detail and r.detail.itemId or itemId
    else
      -- an unconfirmed receipt is an actionable latch (Recover clears it): the collector wait never hides it
      local keep = r.code ~= "delivery_unconfirmed" and self:standing() or nil
      if keep then
        -- the full collector stays the visible wait and its saved result (not replaced by `delivered`); the delivery
        -- blocker is still retried
        self:statusOf(keep)
      else
        if total > 0 then self:record(result("ok", "delivered", { amount = total, itemId = itemId })) end
        self:record(r)
        self:statusOf(r)
      end
      return false, r
    end
  end
  return true
end

-- Whether Setup may take over: the module is parked and verified at its dock with nothing outstanding.
function Service:setupEligible()
  local snap = self.j.snap
  return snap.known == true and snap.pending == nil and snap.post == 0 and snap.pose.f == 0 and snap.action == nil
    and snap.pass == nil and not self.j:latched()
end

-- The live dock proof a local Recover or Setup needs before it acts; the status says why when it fails.
function Service:dockOk()
  local g = self.nav:verifyDock()
  if g.kind == "ok" then return true end
  if not self.j:latched() then self:statusOf(g) end
  return false
end

-- Recover at the verified dock: a fresh herd check without arming a pair, clear verified input cleanup, clear a reviewed
-- product hold.
function Service:doRecover()
  local j = self.j
  local snap = j.snap
  if snap.inputHold ~= nil then
    local r = depot.clearInputHold(self.ctx)
    self:record(r)
    self:statusOf(r)
    self.supplies = nil
  end
  if j:latched() then return end
  if snap.herdHold ~= nil or self.cfg.stations == 2 then
    local check = call(self, "confirmHerd", self:view(), "recover")
    if check ~= nil then
      local r, counts = breed.checkHerd(self.ctx, check)
      -- an incomplete check leaves no count behind: the old ones are no longer evidence
      self.counts = counts
      self:record(r)
      self:statusOf(r)
    end
  end
  if j:latched() then return end
  if j.snap.productHold ~= nil or j.snap.productMisses ~= nil then
    -- true = every post was reviewed; a list = only those posts (the others stay held)
    local reviewed = call(self, "confirmProductReview", self:view())
    local posts = type(reviewed) == "table" and #reviewed > 0 and reviewed or nil
    if reviewed == true or posts then
      local r = products.clearHold(self.ctx, posts)
      self:record(r)
      self:statusOf(r)
    end
  end
  self.hold = nil
end

-- One Breed once: stage the supplies, take the operator's local check, arm one permit and spend it on the two breeder faces.
function Service:breedRequest()
  local j = self.j
  if self.cfg.stations ~= 2 then
    self:status("wait", "breed_unavailable")
    return
  end
  -- no prompt for a Breed that could not be armed anyway
  local snap, now = j.snap, self:now()
  if snap.herdHold ~= nil then
    self:statusOf(result("blocked", "herd_hold", { station = snap.herdHold.faces[1] }))
    return
  end
  if snap.inputHold ~= nil then
    self:statusOf(result("blocked", "input_hold"))
    return
  end
  if snap.nextBreedMs ~= nil and now ~= nil and now < snap.nextBreedMs then
    self:statusOf(result("wait", "breed_wait", { amount = math.ceil((snap.nextBreedMs - now) / 1000) }))
    return
  end
  local r = depot.preflight(self.ctx, { farthestPost = 2, feedCount = 2, milkJobs = 0, woolJobs = 0, cargo = {} })
  if j:latched() or r.code == "interrupted" then return end
  if r.kind ~= "ok" then
    self:statusOf(r)
    return
  end
  self:readSupplies()
  local check = call(self, "confirmHerd", self:view(), "breed")
  if check == nil then
    self:status("wait", "cancelled")
    return
  end
  if self.j.snap.paused then return end
  local permit, a = breed.authorize(self.ctx, check)
  if not permit then
    if a.code == "bad_check" then self.counts = nil end
    self:statusOf(a)
    self:record(a)
    return
  end
  self.permit = permit
  self.counts = copy(permit.counts)
  self:runBreed(permit)
end

-- The live part of a breeding pass. Anything that stops it ends the pair (nothing more is fed) and leaves the way home to the
-- pass gate.
function Service:runBreed(permit)
  local j = self.j
  local function stop(res, r)
    self:cancelPermit()
    self.nav:releaseHold()
    if j:latched() then return end
    if j.snap.pass and j.snap.pass.pair and j.snap.pass.pair.stage ~= "ended" then breed.recover(self.ctx) end
    if res == "blocked" and r then
      self:record(r)
      self:statusOf(r)
    end
  end
  for station = 1, 2 do
    local res, r = self:travel(station, self.rt.workFacing, { window = station == 2 })
    if res ~= "arrived" then return stop(res, r) end
    local halt = self:checkpoint()
    if halt then return stop(halt) end
    self:status("busy", "feeding", { station = station })
    local fr = breed.feed(self.ctx, permit, station)
    self.counts = nil
    if j:latched() then return end
    if j.snap.action ~= nil then return end
    if station == 1 and fr.code ~= "a_fed" then
      self:cancelPermit()
      self:record(fr)
      self:statusOf(fr)
      return
    end
  end
  self:cancelPermit()
end

-- Opens the next product pass when one is due: jobs, staging, then the saved pass. A pass that cannot start now waits for
-- the stock, topology, Retry or the product interval, whichever is first.
function Service:startProduct(now)
  local j = self.j
  self.passNote = nil
  local jobs, notice = products.jobs(self.ctx)
  if j:latched() then return end
  if #jobs == 0 then
    -- everything is held (or the fixture has nothing): nothing to wait for but a local review
    self.hold = { kind = "hold" }
    if notice then self:statusOf(notice) else self:status("ok", "idle") end
    return
  end
  local need, bad = products.need(self.ctx, jobs)
  if not need then
    self.hold = { kind = "pressure", retryAt = now + self.cfg.productSeconds * 1000 }
    self:statusOf(bad)
    return
  end
  local r = depot.preflight(self.ctx, need)
  if j:latched() or r.code == "interrupted" then return end
  if r.kind ~= "ok" then
    self.hold = { kind = "pressure", retryAt = now + self.cfg.productSeconds * 1000 }
    -- a saved intent in the way (an unconfirmed delivery) has its own standing result: the preflight's refusal is not
    -- saved over it, and the action gate shows the real state
    if r.code ~= "action_pending" then self:record(r) end
    self:statusOf(r)
    return
  end
  local b = products.begin(self.ctx, jobs)
  if j:latched() then return end
  if b.kind ~= "ok" then
    self.hold = { kind = "pressure", retryAt = now + self.cfg.productSeconds * 1000 }
    self:statusOf(b)
    return
  end
  local farthest = 0
  for _, job in ipairs(jobs) do
    if job.station > farthest then farthest = job.station end
  end
  local pass = copy(j.snap.pass)
  pass.farthestPost = farthest
  self:commit({ pass = pass })
  self.staged = true
  self.visited = nil
  self.hold = nil
  self:readSupplies()
end

-- Parked at the verified dock with nothing saved: cargo, requests, due work, then wait.
function Service:dockCycle()
  local j = self.j
  local snap = j.snap
  if snap.pose.f ~= 0 or snap.phase ~= "dock" then
    if snap.paused then
      -- paused and not yet at rest: hold where it is
    else
      if not self:setPhase("dock") then return "again" end
      if snap.pose.f ~= 0 then
        local res, r = self:travel(0, 0)
        if res == "blocked" then
          self:routeBlocked(r)
          return "again"
        end
        return "again"
      end
    end
  end
  if snap.paused then return self:pausedIdle() end
  if self.supplies == nil then self:readSupplies() end
  if not self.censused then
    self.censused = true
    self:observe()
    self:publish()
  end
  if self.deliverDue then
    local clear, why = self:deliverAll()
    if j:latched() or why == "latched" then return "again" end
    if why == "paused" or why == "closed" then return "again" end
    self.deliverDue = not clear
    if not clear then
      self.deliverBlocked = true
    else
      self.deliverBlocked = false
      self:readSupplies()
    end
  end
  -- local requests
  if self.want.recover then
    self.want.recover = nil
    if self:dockOk() then self:doRecover() end
    self.deliverDue = true
    return "again"
  end
  if self.want.setup then
    self.want.setup = nil
    if self:setupEligible() then
      if self:dockOk() then return "setup" end
    else
      self:status("wait", "setup_blocked")
    end
  end
  if self.want.breed then
    self.want.breed = nil
    self:breedRequest()
    return "again"
  end
  -- due product work
  local now = self:now()
  if not now then
    self:status("error", "bad_clock")
    self:wait({})
    return "again"
  end
  local enabled = self.cfg.products ~= "off"
  local due = enabled and (snap.nextProductMs == nil or now >= snap.nextProductMs)
  if due and self.hold and self.hold.kind == "pressure" and now < self.hold.retryAt then due = false end
  if due and self.hold and self.hold.kind == "hold" then due = false end
  -- old cargo still awaiting delivery holds active production (milk, wool); a passive egg check needs no receiver
  if due and self.deliverBlocked and self.cfg.products ~= "eggs" then due = false end
  if due then
    self:startProduct(now)
    return "again"
  end
  return self:idle(now)
end

-- Healthy idle: one timer for the next useful moment, no polling.
function Service:idle(now)
  local snap = self.j.snap
  local due, spec = nil, { cores = self.cfg.coreCensus or self.cfg.corePickup, accept = { recover = true, setup = true, breed = true } }
  if self.cfg.products ~= "off" then
    if self.hold and self.hold.kind == "pressure" then
      due = self.hold.retryAt
      spec.stock, spec.topology = true, true
    elseif self.hold == nil then
      due = snap.nextProductMs
    end
    if self.deliverBlocked then
      -- the receiver is not ready: its events and the interval wake the dock too, the product deadline stays its own
      local retry = now + self.cfg.productSeconds * 1000
      if self.cfg.products == "eggs" then due = due and math.min(due, retry) or retry else due = retry end
      spec.stock, spec.topology = true, true
    end
  end
  local st = self.st
  if st == nil or st.state == "busy" or st.state == "off" then
    -- an actionable wait of the last pass (a full collector) stands until the next pass, a restart or a pause included
    local last = snap.lastResult
    if last and last.kind == "wait" and (last.code == "collector_full" or last.code == "delivery_full")
      and snap.productLast and snap.productLast.code == "full" and snap.nextProductMs ~= nil then
      self:status("wait", last.code, last.detail)
    else
      self:status("ok", "idle")
    end
  end
  spec.due = due
  local why = self:wait(spec)
  if why == "cores" then
    self.cores:refresh()
    self.censused = false
  elseif why == "timer" or why == "retry" or why == "stock" or why == "topology" or why == "request" then
    if why ~= "request" or self.hold == nil or self.hold.kind ~= "pressure" then self.hold = nil end
    if self.deliverBlocked or why == "stock" or why == "topology" then self.deliverDue = true end
  end
  return "again"
end

-- A Husbandry count, when the core and the plan give one.
function Service:observe()
  local st = self.cores:status()
  if st.census ~= "active" then
    if self.counts and self.counts.source == "husbandry" then self.counts = nil end
    return
  end
  local counts = self.cores:census()
  if counts then
    self.counts = counts
  elseif self.counts and self.counts.source == "husbandry" then
    self.counts = nil
  end
end

function Service:pausedIdle()
  local snap = self.j.snap
  self:status("off", "paused")
  if self.want.recover then
    self.want.recover = nil
    if self:dockOk() then self:doRecover() end
    return "again"
  end
  if self.want.setup then
    self.want.setup = nil
    if self:setupEligible() and self:dockOk() then return "setup" end
  end
  self.want.breed = nil
  self:wait({ accept = { recover = true, setup = true } })
  return "again"
end

---------------------------------------------------------------------------------------------- the worker

function Service:cycle()
  self.spins = self.spins + 1
  if self.spins > M.SPIN_LIMIT then
    self:status("error", "bad_state", { why = "worker made no progress" })
    self:wait({})
    return nil
  end
  if self.closed then return "closed" end
  self:poll()
  local j = self.j
  if j:latched() then return self:latchedGate() end
  local snap = j.snap
  if not snap.known or snap.pending then return self:poseGate() end
  if snap.action ~= nil then return self:reconcile() end
  if snap.pass ~= nil or away(snap) then
    local r = self:continuePass()
    if r ~= nil then return r end
  end
  return self:dockCycle()
end

function Service:main()
  self.cores:refresh()
  self:status("busy", "starting")
  while true do
    local exit = self:cycle()
    if exit == "closed" or self.closed then return nil end
    if exit == "again" then exit = nil end
    if exit == "setup" or exit == "reload" then return exit end
  end
end

function Service:run()
  self.closed = false
  local ok, exit = pcall(self.main, self)
  self:cancelPermit()
  self:cancelTimer()
  if not ok then error(exit, 0) end
  return exit
end

function Service:close()
  self.closed = true
  self:cancelPermit()
  self:cancelTimer()
end

return M
