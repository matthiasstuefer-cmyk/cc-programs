-- crop_farm.service: runs one saved pass at a time and waits on one actionable timer. It owns no world
-- logic of its own: pose recovery, dock work, travel and crop visits are the journal's, depot's, nav's and
-- visit's, and the optional core's calls come from crop_farm.cores. This module decides which of them
-- runs next from the saved cursor (phase, cell, nextVisit, substep, resume), so a restart anywhere
-- continues the same pass at the next incomplete step, and it shows the outcome as a View.
--
-- hooks (the entry and the board supply them):
--   show(view)             a View, only when it differs from the last one shown
--   startTimer(seconds)    -> id; cancelTimer(id)
--   pullEvent()            -> event, ...  (nil, or "terminate", ends run)
--   takeAction()           -> "retry" | "recover" | "pause" | "resume" | nil, token?, consumed. A Recover
--                         that confirms a prompt carries the prompt's serial (view.detail.blocker.detail.
--                         confirm) the board saw when the operator pressed it; one without it (or with an
--                         old one) only asks for the prompt. The board writes a
--                         pending intent and posts the local wake event crop_farm_action; a turtle call may
--                         filter that event out, so the intent is also read at every safe yield.
--   qualification          deployment record for the optional core (see crop_farm.cores)
--   recoverPose(view)      -> Pose | nil, reanchor?   the operator's F3 reading (world coordinates)
-- View = { phase, code, crop, row?, column?, fuel?, floor?, seeds?, lastPassMs?, nextPassMs?, detail?,
--   cores, paused }. phase is the board state: ok (waiting for the next pass), busy, wait, error or off
--   (paused). detail = { blocker?, candidates?, noGrowth? }: the typed blocker record (kind, code, the
--   module's own detail), the candidate poses of an undecided move or turn, and the 30-minute hint.
--   fuel, floor and seeds come from the last dock preflight: the healthy wait reads nothing.
--
-- One timer at a time (growth wait, the current blocker's retry, or a zero-second yield between active
-- steps). A timer event counts only when its id is the current timer's; a cancelled or unknown id is
-- ignored. A due pass runs once, and the next deadline is stamped from its completion.
-- Order of each active step: the journal phase is committed before the first move that belongs to it; a
-- save failure latches the journal and stops everything (fail closed) until the operator's Retry reads
-- the disk again (Journal:reopen).
local util = require("turtle_lib.util")
local journal = require("crop_farm.journal")
local routeMod = require("crop_farm.route")
local depot = require("crop_farm.depot")
local visit = require("crop_farm.visit")
local coresMod = require("crop_farm.cores")

local copy = util.copy

local M = {}

M.RETRY_SECONDS = 10 -- depot, supply, repair and long blocked-route retries
M.BLOCKED_SECONDS = 1 -- the short waits in place for a blocked route
M.BLOCKED_QUICK = 2 -- how many of those come before the long retry
M.GROWTH_HINT_MS = 30 * 60 * 1000
M.WAKE_EVENT = "crop_farm_action"
local INTENTS = { retry = true, recover = true, pause = true, resume = true }
-- Receipts the operator clears after checking the chest and the ground (never retried blindly).
local TRANSFER_RECEIPT = { delivery_unconfirmed = true, transfer_unreconciled = true }
local RECEIPT = { delivery_unconfirmed = true, transfer_unreconciled = true, input_cleanup = true, unreadable_slot = true }
local CRUISE_Y = routeMod.CRUISE_Y

local Service = {}
Service.__index = Service

local function deepEqual(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not deepEqual(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- ctx = { deps, config, profile, route, journal, nav } as everywhere (the same table the depot writes its
-- observations into). nil, why for anything missing.
function M.new(ctx, hooks)
  if type(ctx) ~= "table" or type(ctx.deps) ~= "table" or type(ctx.config) ~= "table" or type(ctx.profile) ~= "table"
    or type(ctx.route) ~= "table" or type(ctx.journal) ~= "table" or type(ctx.journal.data) ~= "table"
    or type(ctx.nav) ~= "table" then
    return nil, "service: needs the context"
  end
  if type(ctx.deps.nowMs) ~= "function" then return nil, "service: needs deps.nowMs" end
  if type(hooks) ~= "table" then return nil, "service: needs hooks" end
  for _, name in ipairs({ "show", "startTimer", "cancelTimer", "pullEvent", "takeAction" }) do
    if type(hooks[name]) ~= "function" then return nil, "service: hooks." .. name end
  end
  if hooks.recoverPose ~= nil and type(hooks.recoverPose) ~= "function" then return nil, "service: hooks.recoverPose" end
  local cores, why = coresMod.new(ctx, hooks.qualification)
  if not cores then return nil, why end
  -- What the last dock visit saw, and the need a trip home was already made for, come back from the saved
  -- pass: a restart neither forgets the evidence nor repeats the trip.
  local sp = ctx.journal.data.supply
  if sp ~= nil and ctx.depotObs == nil then
    ctx.depotObs = { delivery = sp.delivery, seed = sp.seed, fuel = sp.fuel }
  end
  return setmetatable({
    ctx = ctx, j = ctx.journal, nav = ctx.nav, route = ctx.route, cfg = ctx.config, profile = ctx.profile,
    hooks = hooks, cores = cores, extras = cores:extras(),
    recovered = false, blockedWaits = 0, stats = {}, tripFor = sp and sp.tried or nil,
  }, Service)
end

-- ---------------------------------------------------------------------------------------------
-- Clock, timer and events

local function protect(fn, ...)
  local ok, a = pcall(fn, ...)
  if not ok and a == "Terminated" then error(a, 0) end
  return ok, a
end

-- Now in UTC milliseconds, or nil when the clock does not answer with a value the journal can hold.
function Service:now()
  local ok, v = protect(self.ctx.deps.nowMs)
  if ok and util.isInt(v) and v >= 0 and v <= journal.MAX_MS then return v end
  return nil
end

function Service:disarm()
  local t = self.timer
  self.timer = nil
  if t then self.hooks.cancelTimer(t.id) end
end

-- The one owned timer: whatever was running is cancelled first.
function Service:arm(kind, seconds)
  self:disarm()
  local id = self.hooks.startTimer(seconds)
  self.timer = { id = id, kind = kind }
end

-- An attach or detach of an optional core: the cache only, no wake and no scan.
function Service:invalidateCore(side)
  return self.cores:invalidate(side)
end

-- Stop requested from outside; run returns at its next event.
function Service:close()
  self.closed = true
  self:disarm()
end

-- Records an operator intent. true when it should end the current wait.
function Service:intent(a, token)
  if not INTENTS[a] then return false end
  local d = self.j.data
  if a == "pause" then
    self.pauseReq = true
    return true
  elseif a == "resume" then
    if d.paused or d.pausing or self.pauseReq then
      self.resumeReq = true
      return true
    end
  elseif a == "retry" then
    -- Only a held blocker has anything to retry: during the healthy growth wait Retry does nothing.
    if self.hold ~= nil and self.hold.kind ~= "off" then
      self.retryReq = true
      return true
    end
  elseif a == "recover" then
    if self.hold ~= nil and self.hold.kind == "error" then
      self.recoverReq, self.recoverToken = true, token
      return true
    end
  end
  return false
end

-- Pending local input, read at a safe yield (its wake event may have been filtered by a turtle call).
function Service:takeIntent()
  local a, token = self.hooks.takeAction()
  if a ~= nil then return self:intent(a, token) end
  return false
end

-- Waits for something that changes what to do: the owned timer, a local intent or the end. Everything
-- else (other timers, keys, unrelated rednet) changes nothing and costs nothing.
function Service:wait()
  -- Input whose wake event was filtered out is read before blocking: nothing may be needed to see it.
  if self:takeIntent() then return "wake" end
  while true do
    local event, a = self.hooks.pullEvent()
    if event == nil or event == "terminate" then
      self.closed = true
      return "exit"
    end
    local wake = false
    if event == "timer" then
      if self.timer ~= nil and a == self.timer.id then
        self.timer = nil
        wake = true
      end
    elseif event == "peripheral" or event == "peripheral_detach" then
      self:invalidateCore(a)
    end
    if self:takeIntent() then wake = true end
    if self.closed then return "exit" end
    if wake then return "wake" end
  end
end

-- One step of cooperation between active steps: the board and any pending input get their turn.
function Service:yield()
  self:arm("yield", 0)
  self:wait()
end

-- ---------------------------------------------------------------------------------------------
-- Holds and the view

-- advance() answers "continue" (more work now), "hold" (self.hold says why), "idle" (healthy growth wait).
function Service:setHold(kind, code, detail, seconds)
  self.hold = { kind = kind, code = code or "bad_state", detail = detail, seconds = seconds }
  return "hold"
end

function Service:off()
  self.hold = { kind = "off", code = "paused" }
  return "hold"
end

-- Saves a patch; nil on success, else the hold state that stops (a failed save latches the journal).
function Service:save(patch)
  local ok, why = self.j:commit(patch)
  if ok then return nil end
  if why == "save_failed" or why == "latched" then return self:setHold("error", "save_failed") end
  return self:setHold("error", "bad_state", { why = why })
end

function Service:view(hold)
  local d = self.j.data
  local v = {
    crop = self.profile.key, paused = d.paused == true, cores = self.cores:view(),
    lastPassMs = d.lastPassMs, nextPassMs = d.nextPassMs,
    fuel = self.stats.fuel, floor = self.stats.floor, seeds = self.stats.seeds,
  }
  local site = self.route.sites[d.nextVisit]
  if site and (d.nextVisit > 1 or d.phase ~= "home" or d.resume ~= nil) then v.row, v.column = site.row, site.column end
  -- Where the turtle is, for the words of a blocker: the saved plot is only the work that waits.
  local at = d.pose
  if hold and d.known and not d.pending and type(at) == "table" and at.x == 0 and at.y == 0 and at.z == 0 then v.at = "dock" end
  local detail = {}
  if hold and hold.kind == "off" then
    v.phase, v.code = "off", "paused"
  elseif hold then
    v.phase, v.code = hold.kind, hold.code
    detail.blocker = { kind = hold.kind, code = hold.code, detail = copy(hold.detail) }
    if type(hold.detail) == "table" and hold.detail.candidates then detail.candidates = copy(hold.detail.candidates) end
  elseif self.notice then
    -- A plot that was left as it is: the notice names the plot and the cause before the pass goes on.
    v.phase, v.code = "busy", self.notice.code
    v.row, v.column = self.notice.site.row, self.notice.site.column
    detail.blocker = { kind = "notice", code = self.notice.code, detail = copy(self.notice.detail) }
  elseif self.busy then
    v.phase, v.code = "busy", self.busy
  else
    v.phase, v.code = "ok", d.lastOutcome or "waiting"
  end
  if d.drySinceMs and d.lastPassMs and d.lastPassMs - d.drySinceMs >= M.GROWTH_HINT_MS then detail.noGrowth = true end
  if next(detail) ~= nil then v.detail = detail end
  return v
end

-- Exports the view when something about it really changed.
function Service:publish()
  local v = self:view(self.hold)
  if self.shown ~= nil and deepEqual(self.shown, v) then return end
  self.shown = copy(v)
  self.hooks.show(v)
end

-- ---------------------------------------------------------------------------------------------
-- Results of the modules

-- A module's Result as the next state: progress continues, everything else holds.
function Service:handle(r)
  local k = r.kind
  if k == "ok" or k == "continue" or k == "done" then return "continue" end
  if k == "error" then return self:setHold("error", r.code, r.detail) end
  if k == "wait" then return self:onWait(r) end
  if k == "blocked" then
    local n = self.blockedWaits
    self.blockedWaits = n + 1
    return self:setHold("wait", r.code or "route_blocked", r.detail,
      n < M.BLOCKED_QUICK and M.BLOCKED_SECONDS or M.RETRY_SECONDS)
  end
  if k == "supply" then return self:onSupply(r) end
  return self:setHold("error", "bad_state", { why = "result" })
end

local function inField(d) return d.known and not d.pending and d.cell > 1 and (d.phase == "outbound" or d.phase == "visit") end

-- The dock's observations and the need a trip was made for, as the journal keeps them (false: nothing).
function Service:supplyRecord(tried)
  local o, rec = self.ctx.depotObs, {}
  if type(o) == "table" then
    if o.delivery == "ok" or o.delivery == "full" or o.delivery == "none" then rec.delivery = o.delivery end
    if o.seed == "available" or o.seed == "none" then rec.seed = o.seed end
    if util.isInt(o.fuel) and o.fuel >= 0 then rec.fuel = o.fuel end
  end
  if tried then rec.tried = tried end
  if next(rec) == nil then return false end
  return rec
end

-- A dock trip for `code` is worth it when the last dock visit saw it can help, and never twice for the very
-- same need: the same visit, substep and repair that came back from a trip still short is held in place.
function Service:supplyTrip(code)
  local d = self.j.data
  if not inField(d) then return false end
  local need = table.concat({ d.nextVisit, code, d.substep, d.action and d.action.kind or "-" }, "|")
  if self.tripFor == need then return false end
  if not depot.canResupply(self.ctx, code) then return false end
  self.tripFor = need
  self.leaving = "supply"
  return true
end

function Service:onSupply(r)
  if self:supplyTrip(r.code) then return self:leaveForHome() end
  return self:setHold("wait", r.code, r.detail, M.RETRY_SECONDS)
end

function Service:onWait(r)
  -- Fuel short on the way out: home is worth a trip only when the tank still covers it and the dock has
  -- fuel; otherwise the turtle holds in its cell.
  if r.code == "need_fuel" and type(r.detail) == "table" and type(r.detail.have) == "number" then
    local d = self.j.data
    if inField(d) and r.detail.have >= routeMod.returnMoves(self.route, d.cell, d.pose.y < CRUISE_Y) and self:supplyTrip("need_fuel") then
      return self:leaveForHome()
    end
  end
  return self:setHold("wait", r.code, r.detail, M.RETRY_SECONDS)
end

-- ---------------------------------------------------------------------------------------------
-- Recovery

-- Decides an interrupted move or turn, or holds with its candidates.
function Service:poseStep()
  local d = self.j.data
  if d.known and not d.pending then return nil end
  local r = self.j:recoverPose()
  if r.kind == "ok" then
    self.recovered = false -- queued work has landed: the dock, core and crop actions settle again
    return nil
  end
  return self:handle(r)
end

-- After a restart or a changed pose: the optional core's unsettled call first, then a dock transfer, then
-- the crop action of the current visit, each from the live world after the queue has drained.
function Service:recoverAll()
  local j = self.j
  local r = self.cores:recover()
  if r.kind ~= "ok" then return self:handle(r) end
  r = depot.recover(self.ctx)
  if r.kind ~= "ok" then return self:handle(r) end
  local d = j.data
  if d.phase == "visit" then
    local site = self.route.sites[d.nextVisit]
    if not site then return self:setHold("error", "bad_state", { why = "cursor" }) end
    self.busy = "visit"
    r = depot.cropGate(self.ctx)
    if r.kind ~= "ok" then return self:handle(r) end
    r = visit.recover(self.ctx, site)
    if r.kind ~= "error" then self.recovered = true end
    if r.kind ~= "ok" then return self:handle(r) end
  end
  self.recovered = true
  return nil
end

-- The operator's Recover: the F3 reading for an undecided pose, or a confirmed dock receipt.
function Service:operatorRecover()
  local j = self.j
  local d = j.data
  if not d.known or d.pending then
    if not self.hooks.recoverPose then return nil end
    local pose, reanchor = self.hooks.recoverPose(self:view(self.prevHold))
    if pose == nil then return nil end
    local r = j:confirmPose(pose, reanchor == true)
    if r.kind == "error" and r.code == "stale_reading" then r = j:confirmPose(pose, reanchor == true) end
    if r.kind == "error" then return self:handle(r) end
    self.recovered = false
    return nil
  end
  local a, prev = d.action, self.prevHold
  if prev ~= nil and RECEIPT[prev.code] then
    -- Evidence of a transfer nobody can confirm is discarded only by a second, explicit Recover of the
    -- very hold that asked for it; a cleanup receipt is never forced: the depot reads the slots again.
    if a ~= nil and a.kind == "transfer" and TRANSFER_RECEIPT[prev.code] then
      local serial = type(prev.detail) == "table" and prev.detail.confirm or nil
      if serial == nil or self.recoverToken ~= serial then
        -- Only a Recover pressed on the shown prompt (it carries that prompt's serial) confirms.
        self.promptSerial = (self.promptSerial or 0) + 1
        local detail = copy(prev.detail) or {}
        detail.confirm = self.promptSerial
        return self:setHold("error", prev.code, detail)
      end
      local bad = self:save({ action = false })
      if bad then return bad end
    end
    self.recovered = false
  end
  return nil
end

-- The operator's Retry after a failed save: the disk is read again; the memory is not trusted.
function Service:reopen()
  if not self.j.latched then return nil end
  local ok, why = self.j:reopen()
  if not ok then
    local code = type(why) == "string" and string.match(why, "^(%a+):") or "bad_state"
    return self:setHold("error", code, { why = why })
  end
  self.recovered = false
  return nil
end

-- ---------------------------------------------------------------------------------------------
-- Travel

local function isTurn(op) return op == "turnLeft" or op == "turnRight" end

-- One step toward cruise cell `target`: the way down a lowered column visit first, then the next leg step.
function Service:travel(target)
  local j = self.j
  local d = j.data
  local outbound = target > d.cell
  local step
  if d.pose.y ~= CRUISE_Y then
    step = routeMod.vertical(self.route, d.cell, "up", d.pose.f)
    outbound = false
  else
    local steps = routeMod.leg(self.route, d.cell, target, d.pose.f)
    step = steps and steps[1]
  end
  if not step then return self:setHold("error", "bad_state", { why = "route" }) end
  local r = self.nav:step(step, outbound)
  if r.kind ~= "ok" then return self:handle(r) end
  self.blockedWaits = 0
  -- A core that was hidden shows after any journaled turn.
  if isTurn(step.op) then
    local found = self.cores:discover(false)
    if found.kind ~= "ok" then return self:handle(found) end
  end
  return "continue"
end

-- Back to the dock from the visit or the way out, for a supply or a pause: up to cruise first, then the
-- exact visit, substep and held crop repair are saved with the return phase in one write.
function Service:leaveForHome()
  local j = self.j
  local d = j.data
  self.busy = "returning"
  -- An action that cannot be carried home holds before any leg, whatever the height.
  if d.phase == "visit" and d.action ~= nil and not journal.CROP_KINDS[d.action.kind] then
    return self:setHold("wait", "action_busy", nil, M.RETRY_SECONDS)
  end
  if d.pose.y ~= CRUISE_Y then
    local v = routeMod.vertical(self.route, d.cell, "up", d.pose.f)
    if not v then return self:setHold("error", "bad_state", { why = "route" }) end
    local r = self.nav:step(v, false)
    if r.kind ~= "ok" then return self:handle(r) end
    return "continue"
  end
  local patch = { phase = "returning", supply = self:supplyRecord(self.tripFor) }
  if self.leaving == "pause" then patch.pausing = true end
  if d.phase == "visit" then
    patch.resume = { visit = d.nextVisit, substep = d.substep }
    local a = d.action
    if a ~= nil then
      patch.resume.action = copy(a)
      patch.action = false
    end
  end
  local bad = self:save(patch)
  if bad then return bad end
  self.leaving = nil
  return "continue"
end

-- ---------------------------------------------------------------------------------------------
-- Pause

-- Guarded dock work for a stop at the dock: the cargo is delivered and seed is topped up, by the depot's own
-- checks. No departure check (the next cut's supplies and room are not needed to stop). nil, else the hold.
function Service:dockWork()
  self.busy = "dock"
  local r = depot.deliver(self.ctx)
  if r.kind ~= "ok" then return self:handle(r) end
  r = depot.topUp(self.ctx)
  -- A seed chest that cannot give is no reason to stay awake: the next departure finds that out.
  if r.kind ~= "ok" and not (r.kind == "wait" and r.code == "seed_source") then return self:handle(r) end
  return nil
end

-- An operator pause waits for a safe boundary: between visits, at a held visit (the repair rides home in
-- the resume), at the dock, or in place with a blocked step. Never in the middle of a cut.
function Service:applyPause()
  local d = self.j.data
  if d.paused then
    self.pauseReq = false
    return nil
  end
  if not d.known or d.pending then return nil end
  local prev = self.prevHold
  local held = prev ~= nil and prev.kind == "wait"
  if d.phase == "home" and self.nav:atHome() then
    if d.nextVisit > #self.route.sites then return nil end -- the pass is completed first
    -- Away from a plain wait at the dock (a replay or a supply return): the cargo goes into the chest first.
    if d.nextVisit > 1 or d.resume ~= nil then
      local st = self:dockWork()
      if st then return st end
    end
    local bad = self:save({ paused = true, pausing = false })
    if bad then return bad end
    self.pauseReq = false
    return nil
  end
  if d.phase == "returning" then return nil end -- applied on arrival at the dock
  if prev ~= nil and prev.code == "route_blocked" then
    local bad = self:save({ paused = true, pausing = false })
    if bad then return bad end
    self.pauseReq = false
    return nil
  end
  if d.leg == nil and d.cell > 1 and (d.phase == "outbound" or (d.phase == "visit" and held)) then
    self.leaving = "pause"
    return self:leaveForHome()
  end
  return nil
end

-- ---------------------------------------------------------------------------------------------
-- Stages

-- The qualifications every way out of the dock needs, checked before any turn, move or dock work: the clear-air
-- reading (no pass starts without it: no unload, no fuel burned, nothing saved), the crop's own evidence (tool,
-- drops, seed, column geometry) and the dock chests the crop path uses. nil when all hold, else the hold. Nothing
-- is cleared or saved: a saved leg, resume or action stays as it was.
function Service:departGate()
  if not self.nav:canTravel() then return self:setHold("error", "dock_unqualified", { what = "the clear-air reading" }) end
  local gate = visit.qualify(self.ctx)
  if gate then return self:handle(gate) end
  local r = depot.cropGate(self.ctx)
  if r.kind ~= "ok" then return self:handle(r) end
  return nil
end

-- Waiting at the dock between passes, or about to start one (or to replay to a saved visit).
function Service:homeStage(now)
  local d = self.j.data
  -- Home with every plot done (a re-anchor after the last visit): the pass only has its delivery left.
  if d.nextVisit > #self.route.sites then
    if not self.nav:atHome() then return self:setHold("error", "bad_state", { why = "dock" }) end
    return self:finishPass()
  end
  local fresh = d.nextVisit == 1 and d.substep == "check" and d.resume == nil
  -- The saved pass of an older config is finished: no new pass starts on a route the config no longer names.
  if fresh and self.ctx.finishOnly then return self:setHold("wait", "config_changed") end
  if fresh and d.nextPassMs ~= nil and now < d.nextPassMs then
    -- Never longer than one poll from now (a clock set back must not strand the farm).
    local left = math.min(d.nextPassMs - now, self.cfg.pollSeconds * 1000)
    self.idleSeconds = left / 1000
    return "idle"
  end
  if not self.nav:atHome() then return self:setHold("error", "bad_state", { why = "dock" }) end
  local held = self:departGate()
  if held then return held end
  self.busy = "dock"
  local r = depot.preflight(self.ctx, d.nextVisit)
  if r.kind ~= "ok" then return self:handle(r) end
  self.stats = { fuel = r.detail.fuel, floor = r.detail.floor, seeds = r.detail.seeds }
  -- The sides of the turtle show their cores only after a turn: the dock check just made one.
  r = self.cores:discover(true)
  if r.kind ~= "ok" then return self:handle(r) end
  if not self.nav:atDock() then
    r = self.nav:verifyDock()
    if r.kind ~= "ok" then return self:handle(r) end
  end
  local patch = { phase = "outbound", supply = self:supplyRecord(not fresh and self.tripFor or nil) }
  if fresh then
    patch.passSawMature, patch.budget, patch.resume = false, false, false
    self.passStartMs = now
    self.siteBlocked = false
  end
  local bad = self:save(patch)
  if bad then return bad end
  self.blockedWaits = 0
  return "continue"
end

function Service:outboundStage()
  local d = self.j.data
  self.busy = "outbound"
  local site = self.route.sites[d.nextVisit]
  if not site then
    local bad = self:save({ phase = "returning" })
    if bad then return bad end
    return "continue"
  end
  if d.cell == site.cell and d.pose.y == CRUISE_Y then
    local patch = { phase = "visit" }
    -- A resume without a repair has done its work once the turtle stands at its visit.
    if d.resume ~= nil and d.resume.action == nil and d.resume.visit == d.nextVisit then patch.resume = false end
    local bad = self:save(patch)
    if bad then return bad end
    return "continue"
  end
  -- A saved outbound pass resumed at the dock (or a leg saved on the way) meets the same gates as a fresh departure,
  -- before the marker turn and before any move: a qualification withdrawn since the pass began holds it here.
  local held = self:departGate()
  if held then return held end
  -- A restart (or any pose verdict) voids the dock check: the marker is read again before the first move.
  if d.cell == 1 and not self.nav:atDock() then
    local r = self.nav:verifyDock()
    if r.kind ~= "ok" then return self:handle(r) end
    return "continue"
  end
  return self:travel(site.cell)
end

function Service:visitStage()
  local d = self.j.data
  self.busy = "visit"
  local site = self.route.sites[d.nextVisit]
  if not site then return self:setHold("error", "bad_state", { why = "cursor" }) end
  local r = depot.cropGate(self.ctx)
  if r.kind ~= "ok" then return self:handle(r) end
  r = visit.step(self.ctx, site, self.extras)
  if r.kind == "done" then
    self.tripFor, self.blockedWaits = nil, 0
    if r.code == "site_blocked" then
      self.siteBlocked = true
      self.notice = { code = "site_blocked", detail = r.detail, site = site }
    end
  end
  return self:handle(r)
end

-- The pass is over: the cargo goes into the delivery chest, and one write completes the pass and stamps
-- the next deadline from now.
function Service:finishPass()
  local j = self.j
  self.busy = "deliver"
  local r = depot.deliver(self.ctx)
  if r.kind ~= "ok" then return self:handle(r) end
  local now = self:now()
  if not now then return self:setHold("error", "bad_state", { why = "clock" }) end
  local d = j.data
  local patch = {
    phase = "home", nextVisit = 1, substep = "check", resume = false, budget = false, leg = false,
    passSawMature = false, lastPassMs = now,
    nextPassMs = math.min(now + self.cfg.pollSeconds * 1000, journal.MAX_MS),
    lastOutcome = self.siteBlocked and "site_blocked" or "ok",
    supply = self:supplyRecord(nil),
  }
  if d.pausing then patch.paused, patch.pausing = true, false end
  -- A pass that saw no mature crop starts (or keeps) the dry stretch; one that did ends it.
  if d.passSawMature then
    patch.drySinceMs = false
  else
    patch.drySinceMs = d.drySinceMs or self.passStartMs or now
  end
  local bad = self:save(patch)
  if bad then return bad end
  self.siteBlocked, self.tripFor, self.passStartMs = false, nil, nil
  return "continue"
end

function Service:returningStage()
  local j = self.j
  local d = j.data
  self.busy = "returning"
  if not self.nav:atHome() then return self:travel(1) end
  if d.nextVisit <= #self.route.sites then
    -- Home for a supply or a pause with work left: the cursor and the resume stay as they are.
    local patch = { phase = "home" }
    if self.pauseReq or d.pausing then
      local st = self:dockWork()
      if st then return st end
      patch.paused, patch.pausing = true, false
      self.pauseReq = false
    end
    local bad = self:save(patch)
    if bad then return bad end
    return "continue"
  end
  return self:finishPass()
end

function Service:dispatch(now)
  local d = self.j.data
  if self.leaving and (d.phase == "visit" or d.phase == "outbound") then return self:leaveForHome() end
  self.leaving = nil
  if d.phase == "home" then return self:homeStage(now) end
  if d.phase == "outbound" then return self:outboundStage() end
  if d.phase == "visit" then return self:visitStage() end
  return self:returningStage()
end

-- ---------------------------------------------------------------------------------------------
-- The loop

-- One decision from the saved state. Returns "continue", "hold" or "idle".
function Service:advance()
  local j = self.j
  self.prevHold, self.hold, self.busy, self.notice = self.hold, nil, nil, nil
  local now = self:now()
  if not now then return self:setHold("error", "bad_state", { why = "clock" }) end
  if self.retryReq then
    self.retryReq = false
    local st = self:reopen()
    if st then return st end
  end
  if j.latched then return self:setHold("error", "save_failed") end
  if self.recoverReq then
    self.recoverReq = false
    local st = self:operatorRecover()
    self.recoverToken = nil
    if st then return st end
  end
  if self.resumeReq then
    self.resumeReq, self.pauseReq = false, false
    if self.leaving == "pause" then self.leaving = nil end
    if j.data.paused or j.data.pausing then
      local bad = self:save({ paused = false, pausing = false })
      if bad then return bad end
      self.recovered = false
    end
  end
  local st = self:poseStep()
  if st then return st end
  if j.data.paused then return self:off() end
  local held = j.data.action
  if not self.recovered or (held ~= nil and held.kind == "weak") then
    st = self:recoverAll()
    if st then return st end
  end
  if self.pauseReq then
    st = self:applyPause()
    if st then return st end
    if j.data.paused then return self:off() end
  end
  return self:dispatch(now)
end

function Service:loop()
  if self.j.data.pausing then self.pauseReq = true end -- asked for before the restart
  self:takeIntent()
  while not self.closed do
    local st = self:advance()
    self:publish()
    if st == "continue" then
      self:yield()
    else
      if st == "idle" then
        self:arm("growth", self.idleSeconds)
      elseif st == "hold" and self.hold.seconds then
        self:arm("retry", self.hold.seconds)
      else
        self:disarm()
      end
      self:wait()
    end
  end
end

-- Runs the farm until the events end or close(). Whatever way it ends (an end of events, a termination
-- or an error), the owned timer is cancelled first. An error is raised again: a crash is a crash.
function Service:run()
  if self.running then return nil, "service: already running" end
  self.running = true
  local ok, err = pcall(self.loop, self)
  self:disarm()
  self.running = false
  if not ok then error(err, 0) end
  return "stopped"
end

return M
