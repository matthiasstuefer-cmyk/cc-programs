-- Route turtle service: answers route.v1 messages for programs/route_turtle.lua.
-- serve() reads the network (ep:receive, which drains the endpoint's pending queue first)
-- and dispatches what ep:accept lets through; work() runs jobs, home trips and recording
-- commands one at a time from a queue. Idle, both block in os.pullEvent: no timers, no
-- polling, nothing sent.
--
-- Every message field is untrusted: types and lengths are checked before use, and a
-- refusal acks data.err. A run is acked { jobId } (the run message's id); its progress,
-- done and failed messages carry jobId. Results (last 20) live in results.dat with the id
-- of each sender's last run, so a run retried across a reboot is acked again with the same
-- jobId instead of running twice; status returns the sender's last result.
local route_job = require("src.lib.route_job")
local route_library = require("src.lib.route_library")
local route_pose = require("src.lib.route_pose")
local route_travel = require("src.lib.route_travel")
local route_recorder = require("src.lib.route_recorder")
local route_libstore = require("src.lib.route_libstore")
local route_results = require("src.lib.route_results")
local route_util = require("src.lib.route_util")
local route_recovery = require("src.lib.route_recovery")
local route_steps = require("src.lib.route_steps")
local route_supply = require("src.lib.route_supply")
local state = require("turtle_lib.state")

local M = {}
M.MAP_FILE = "state/route/map.dat"
M.MAX_TEXT = route_results.MAX_TEXT
M.MAX_JOB_NAME = 64
M.MAX_PATH = route_results.MAX_PATH
M.DEFAULT_LOG = 20
M.MAX_LOG = 50
-- Recording moves between map saves (the map is also saved after every job and on stop).
M.MAP_SAVE_EVERY = 16
-- While a job or home trip runs, the map is also saved after this many changed cells, and
-- at least every MAP_SAVE_SECS of activity (never while idle: only a change triggers it).
M.MAP_SAVE_CELLS = 64
M.MAP_SAVE_SECS = 300
-- Seconds a facing question waits for an answer (pocket or turtle screen) before the
-- recovery gives up: the pose becomes unknown and a re-zero at the dock works.
M.ASK_TIMEOUT = 120
M.WORK_EVENT = "route_work"
M.RECOVER_RETRIES = 4 -- boot recovery attempts after a failed save
M.RECOVER_RETRY_DELAY = 2 -- seconds between them
M.REDRAW_EVENT = "route_redraw"
M.ANSWER_EVENT = "route_answer"

local HOME = route_util.HOME
local copy = route_util.copy
local isInt = route_util.isInt

local function now()
  return os.epoch("utc") / 1000
end

local text, flatPath, summarize, poseCopy = route_results.text, route_results.flatPath, route_results.summarize,
  route_results.poseCopy

local Service = {}
Service.__index = Service

-- deps: ep (route_proto endpoint), pose, map, lib, libDir, cfg, turtle, peripheral?,
-- redstone?, log (route_log), label?, paths? { job, results, map, action }, sleep? (default
-- the global sleep), and for tests now, queueEvent, pullEvent, startTimer, cancelTimer, fatal(err).
function M.new(deps)
  local paths = deps.paths or {}
  local self = setmetatable({
    ep = deps.ep,
    pose = deps.pose,
    map = deps.map,
    lib = deps.lib,
    libDir = deps.libDir or route_library.DEFAULT_DIR,
    cfg = deps.cfg or {},
    turtle = deps.turtle,
    peripheral = deps.peripheral,
    redstone = deps.redstone,
    log = deps.log,
    label = deps.label,
    paths = { job = paths.job or route_job.JOB_FILE, results = paths.results or route_results.PATH,
      map = paths.map or M.MAP_FILE, action = paths.action or route_recorder.ACTION_FILE },
    sleep = deps.sleep or sleep,
    restart = deps.restart, -- fn(): reboots the turtle (default os.reboot); the program also stops its presence
    canRestart = deps.canRestart, -- fn() -> true when a reboot brings the service back (a startup file is ours)
    now = deps.now,
    queueEvent = deps.queueEvent or os.queueEvent,
    pullEvent = deps.pullEvent or os.pullEvent,
    startTimer = deps.startTimer,
    cancelTimer = deps.cancelTimer,
    fatal = deps.fatal,
    queue = { { kind = "boot" } },
    current = nil,
    abortFlag = false,
    pauseFlag = false, -- a pause was asked for: the running job stops where it stands, state kept (route_job)
    restartFlag = false, -- a restart was asked for: work() reboots at its next idle moment
    poseChecked = false,
    pendingResume = false,
    question = nil,
    qid = 0,
    mapMoves = 0,
    mapDirty = false,
    mapSavedAt = nil,
    mapSavedVersion = deps.map and deps.map:version() or 0,
    saveFailed = nil,
    running = true,
  }, Service)
  self.map.onChange = function()
    self:mapChanged()
  end
  self.results = route_results.open(self.paths.results)
  self.recorder = route_recorder.new({
    pose = self.pose, map = self.map, turtle = self.turtle, peripheral = self.peripheral, lib = self.lib,
    libDir = self.libDir, cfg = self.cfg, actionFile = self.paths.action,
    jobCtx = function()
      return self:jobCtx()
    end,
    saveMap = function(force)
      self:saveMap(force)
    end,
    moved = function()
      self.mapDirty = true
      self.mapMoves = self.mapMoves + 1
    end,
  })
  return self
end

function Service:secs()
  return self.now and self.now() or now()
end

function Service:redraw()
  self.queueEvent(M.REDRAW_EVENT)
end

-- Saves the map when it changed: forced, or every MAP_SAVE_EVERY recording moves. A
-- failed save never stops the turtle: it is kept in saveFailed (status, results) and the
-- map stays dirty for the next try.
function Service:saveMap(force)
  if not self.mapDirty then
    return true
  end
  if not force and self.mapMoves < (self.cfg.mapSaveEvery or M.MAP_SAVE_EVERY) then
    return true
  end
  local ok, a, b = pcall(self.map.save, self.map, self.paths.map)
  if ok and a then
    self.mapDirty, self.mapMoves, self.saveFailed = false, 0, nil
    self.mapSavedAt, self.mapSavedVersion = self:secs(), self.map:version()
    return true
  end
  local err = text("map: " .. tostring(ok and b or a))
  self.saveFailed = err
  return false, err
end

-- Map change hook: while a job or home trip runs, saves after MAP_SAVE_CELLS changes or
-- MAP_SAVE_SECS since the last save.
function Service:mapChanged()
  self.mapDirty = true
  local c = self.current
  if not c or (c.kind ~= "job" and c.kind ~= "home") or self.savingMap then
    return
  end
  local now = self:secs()
  self.mapSavedAt = self.mapSavedAt or now
  if self.map:version() - self.mapSavedVersion >= (self.cfg.mapSaveCells or M.MAP_SAVE_CELLS)
    or now - self.mapSavedAt >= (self.cfg.mapSaveSecs or M.MAP_SAVE_SECS) then
    self.savingMap = true
    self:saveMap(true)
    self.savingMap = false
  end
end

-- "known" (recovered and confirmed), "pending" (recovery has not run or its verdict is not
-- saved yet: the journal is still pending) or "unknown".
function Service:poseState()
  if not self.pose:known() then
    return "unknown"
  end
  return self.poseChecked and not self.pose:hasPending() and "known" or "pending"
end

-- The saved job state, when a job was interrupted or stopped resumably.
function Service:savedJob()
  local file = self.paths.job
  if not (fs.exists(file) or fs.exists(file .. ".tmp")) then
    return nil
  end
  local st = state.load(file)
  return type(st) == "table" and type(st.job) == "string" and st or nil
end

function Service:jobSummary()
  local c = self.current
  return c and { id = c.id, name = c.name, kind = c.kind, step = c.step, text = c.text, from = c.from } or nil
end

local function savedSummary(st)
  return st and { id = type(st.id) == "string" and st.id or nil, name = st.job, step = isInt(st.path and st.path[1]) and st.path[1] or nil,
    paused = st.paused == true or nil } or nil
end

-- The route_job/route_travel ctx for the current work.
function Service:jobCtx()
  return {
    pose = self.pose, map = self.map, turtle = self.turtle, lib = self.lib, cfg = self.cfg, jobFile = self.paths.job,
    log = self.log, redstone = self.redstone, peripheral = self.peripheral, sleep = self.sleep, now = self.now,
    pullEvent = self.pullEvent, startTimer = self.startTimer, cancelTimer = self.cancelTimer,
    abort = function()
      return self.abortFlag or self.pauseFlag -- a pause stops the job like an abort; route_job tells them apart
    end,
    pausing = function()
      return self.pauseFlag and not self.abortFlag
    end,
    progress = function(i, msg, pose, path)
      self:progress(i, msg, pose, path)
    end,
    report = function(e)
      self:progress(nil, "blocked by " .. tostring(type(e.block) == "table" and e.block.name or e.block or "something"), e.pos)
    end,
  }
end

-- Reply failures a smaller reply can report; anything else (no modem) cannot be answered.
local TOO_LARGE = { ["nested too deep"] = true, ["too many values"] = true, ["string too long"] = true,
  ["key too long"] = true }

function Service:reply(to, msg, data)
  local ok, err = self.ep:ack(to, msg, data)
  if not ok and err ~= "no modem" then
    self.ep:ack(to, msg, { err = TOO_LARGE[err] and "too_large" or "bad_reply", detail = text(err) })
  end
end

local function refuse(self, from, msg, reason, extra)
  local d = extra or {}
  d.err = reason
  self:reply(from, msg, d)
end

-- Progress to the starter: step index, text, pose and path. The pose is nil unless it is
-- confirmed (a stationary job may run before recovery or without a dock).
function Service:progress(i, msg, pose, path)
  local c = self.current
  if not c then
    return
  end
  c.step, c.text = isInt(i) and i or c.step, text(msg)
  if isInt(c.from) then
    self.ep:send(c.from, "progress", { jobId = c.id, job = c.name, step = c.step, text = c.text,
      pose = self:poseState() == "known" and poseCopy(pose) or nil, path = flatPath(path) })
  end
  self:redraw()
end

-- Ends the current work: done/failed to the starter, kept in results.dat.
function Service:finish(item, ok, f)
  local res = summarize(not ok and f or nil)
  res.type, res.jobId, res.job, res.t, res.to = ok and "done" or "failed", item.id, item.name, self:secs(), item.from
  res.saveFailed = res.saveFailed or self.saveFailed
  if not ok then
    res.resumable = route_job.RESUMABLE[res.reason] or (res.reason == "cannot_resume" and self:savedJob() ~= nil) or nil
  end
  self.results:add(res)
  if isInt(item.from) then
    local body = copy(res)
    body.to, body.type = nil, nil
    self.ep:send(item.from, res.type, body)
  end
  self.current = nil
  self.abortFlag = false -- an abort ends with its work, never reaching a later recording action
  self.pauseFlag = false
  self:redraw()
end

-- Queues work and marks the turtle busy at once, so a second run is refused right away.
function Service:start(from, msg, item)
  item.id = item.id or msg.id
  item.from = from
  self.results:started(from, msg.id, item.id)
  self.current = { kind = item.kind, id = item.id, name = item.name, from = from, step = 0, text = "queued" }
  self.abortFlag, self.pauseFlag = false, false
  self.queue[#self.queue + 1] = item
  self.queueEvent(M.WORK_EVENT)
  self:reply(from, msg, { jobId = item.id })
  self:redraw()
end

-- Why the saved job cannot resume yet, or nil: a moving job needs the dock and a confirmed pose
-- (a stationary one needs neither). A job that does not prepare is left to route_job.resume to report.
function Service:resumeBlock(saved)
  local p = route_library.prepare(self.lib, saved.job, saved.inputs, self.cfg, self.pose:dock())
  if p and p.stationary then
    return nil
  elseif not self.pose:dock() then
    return "no_dock"
  elseif self:poseState() ~= "known" then
    return "unknown_pose"
  end
  return nil
end

function Service:recPending()
  for _, item in ipairs(self.queue) do
    if item.kind == "rec" then
      return true
    end
  end
  return false
end

-- Refusal reason when the turtle cannot take new work now, or nil.
function Service:blocked()
  if self.restartFlag then
    return "restarting" -- a confirmed restart: nothing may start ahead of it
  elseif self.current then
    return "busy", { job = self:jobSummary() }
  elseif self.recorder:active() or self:recPending() then
    return "recording"
  end
  return nil
end

local function resumeItem(self, st)
  local item = { kind = "job", resume = true, name = st.job, id = type(st.id) == "string" and st.id or ("resume-" .. string.format("%.0f", self:secs() * 1000)),
    from = isInt(st.startedBy) and st.startedBy or nil }
  self.current = { kind = "job", id = item.id, name = item.name, from = item.from, step = 0, text = "resuming" }
  self.abortFlag, self.pauseFlag = false, false
  return item
end

-- Handlers ------------------------------------------------------------------------------

local H = {}

function H.status(self, from, msg)
  local ps = self:poseState()
  local pose = ps == "known" and self.pose:get() or nil
  local dock = self.pose:dock()
  local fuel = self.turtle.getFuelLevel()
  self:reply(from, msg, {
    label = self.label, paired = true, busy = self.current ~= nil, job = self:jobSummary(),
    saved = not self.current and savedSummary(self:savedJob()) or nil,
    pose = pose, poseState = ps, compass = pose and dock and route_pose.facingToCompass(dock.compass, pose.f) or nil,
    dock = dock ~= nil, fuel = fuel, mapCells = self.map:count(), mapFull = self.map:full(),
    recording = self.recorder:active(), ask = self.question and copy(self.question) or nil,
    last = self.results:lastFor(from), saveFailed = self.saveFailed,
  })
end

function H.run(self, from, msg)
  local retried = self.results:retryOf(from, msg.id)
  if retried then
    return self:reply(from, msg, { jobId = retried }) -- a retry from before a reboot
  end
  local reason, extra = self:blocked()
  if reason then
    return refuse(self, from, msg, reason, extra)
  end
  local saved = self:savedJob()
  if msg.resume == true then
    if not saved or self.pendingResume then
      return refuse(self, from, msg, saved and "unknown_pose" or "no_saved_job")
    end
    local why = self:resumeBlock(saved)
    if why then
      return refuse(self, from, msg, why)
    end
    local item = resumeItem(self, saved)
    item.from = from
    return self:start(from, msg, item)
  end
  if type(msg.job) ~= "string" or #msg.job == 0 or #msg.job > M.MAX_JOB_NAME then
    return refuse(self, from, msg, "bad_job")
  end
  if msg.inputs ~= nil and type(msg.inputs) ~= "table" then
    return refuse(self, from, msg, "bad_inputs")
  end
  if saved then
    return refuse(self, from, msg, "job_in_progress", { saved = savedSummary(saved) })
  end
  -- Item inputs given as turtle slots (or a declared default slot) become item names now,
  -- so validation, the fuel estimate and job state (resume) use the names, never the slot.
  local inputs, serr = route_library.resolveSlots(self.lib, msg.job, msg.inputs, function(n)
    return self.turtle.getItemDetail(n)
  end)
  if not inputs then
    return refuse(self, from, msg, "rejected", { detail = text(serr) })
  end
  local dock = self.pose:dock()
  local p, err = route_library.prepare(self.lib, msg.job, inputs, self.cfg, dock)
  if not p then
    return refuse(self, from, msg, "rejected", { detail = text(err) })
  end
  if not p.stationary then
    if not dock then
      return refuse(self, from, msg, "no_dock")
    elseif self:poseState() ~= "known" then
      return refuse(self, from, msg, "unknown_pose", { poseState = self:poseState() })
    end
  end
  self:start(from, msg, { kind = "job", name = msg.job, inputs = inputs, stationary = p.stationary })
end

function H.abort(self, from, msg)
  if self.current then
    self.abortFlag = true
    self.queueEvent(route_job.ABORT_EVENT) -- wakes an event-only wait at once
    return self:reply(from, msg, { aborting = true, job = self:jobSummary() })
  end
  local saved = self:savedJob()
  if saved then -- a stopped resumable job: abort discards it
    route_job.cancel({ jobFile = self.paths.job })
    self.pendingResume = false
    self:redraw()
    return self:reply(from, msg, { cancelled = saved.job })
  end
  refuse(self, from, msg, "not_busy")
end

function H.home(self, from, msg)
  local reason, extra = self:blocked()
  if reason then
    return refuse(self, from, msg, reason, extra)
  end
  if not self.pose:dock() then
    return refuse(self, from, msg, "no_dock")
  elseif self:poseState() ~= "known" then
    return refuse(self, from, msg, "unknown_pose")
  end
  self:start(from, msg, { kind = "home", name = "home" })
end

-- The turtle's inventory, read-only: { slots = { [slot] = { name, count } } }.
function H.inv_get(self, from, msg)
  local slots = {}
  for slot = 1, route_util.SLOTS do
    local d = self.turtle.getItemDetail(slot)
    if type(d) == "table" and type(d.name) == "string" then
      slots[slot] = { name = text(d.name), count = isInt(d.count) and d.count or 0 }
    end
  end
  self:reply(from, msg, { slots = slots })
end

function H.unpair(self, from, msg)
  self:reply(from, msg, { unpaired = true })
  self.ep:unpair(from)
  self:redraw()
end

function H.lib_get(self, from, msg)
  local kind, name = msg.kind, msg.name
  if kind == nil then
    return self:reply(from, msg, { counts = route_libstore.counts(self.lib) })
  elseif not route_libstore.KINDS[kind] then
    return refuse(self, from, msg, "bad_kind")
  elseif name == nil then
    local names, info = route_libstore.summary(self.lib, kind)
    return self:reply(from, msg, { kind = kind, names = names, info = info })
  elseif type(name) ~= "string" or self.lib[kind][name] == nil then
    return refuse(self, from, msg, "unknown_name")
  end
  self:reply(from, msg, { kind = kind, name = name, entry = copy(self.lib[kind][name]) })
end

function H.lib_put(self, from, msg)
  local reason, extra = self:blocked()
  if reason then
    return refuse(self, from, msg, reason, extra)
  end
  local ok, why, detail = route_libstore.put(self.lib, self.libDir, msg.kind, msg.name, msg.entry, self.cfg, self.pose:dock())
  if not ok then
    return refuse(self, from, msg, why, { detail = detail ~= nil and text(detail) or nil })
  end
  self:reply(from, msg, msg.entry == nil and { deleted = true } or { saved = true })
end

function H.log_get(self, from, msg)
  local n = msg.n
  if n == nil then
    n = M.DEFAULT_LOG
  elseif not (isInt(n) and n >= 1 and n <= M.MAX_LOG) then
    return refuse(self, from, msg, "bad_count")
  end
  if not self.log then
    return refuse(self, from, msg, "no_log")
  end
  local newest = self.results:newest()
  local run = self.current and self.current.id or (newest and newest.jobId)
  self:reply(from, msg, { entries = self.log:entries(n), run = run, totals = run and self.log:totals(run) or {} })
end

route_recovery.install(Service, H, M, { refuse = refuse, resumeItem = resumeItem })

local function recCommand(self, from, msg)
  if self.restartFlag then
    return refuse(self, from, msg, "restarting")
  elseif self.current then
    return refuse(self, from, msg, "busy", { job = self:jobSummary() })
  end
  if msg.type ~= "rec_start" and not self.recorder:active() and not self:recPending() then
    return refuse(self, from, msg, "not_recording")
  end
  if msg.type == "rec_start" and self:poseState() ~= "known" then
    return refuse(self, from, msg, "unknown_pose")
  end
  if msg.type == "rec_start" and self:savedJob() then
    -- Recording would move the turtle away from a stopped job; resume or abort it first.
    return refuse(self, from, msg, "job_saved", { saved = savedSummary(self:savedJob()) })
  end
  self.queue[#self.queue + 1] = { kind = "rec", from = from, msg = msg }
  self.queueEvent(M.WORK_EVENT)
end

for name in pairs({ rec_start = true, rec_move = true, rec_action = true, rec_undo = true, rec_mark_place = true,
  rec_end_pattern = true, rec_observe = true, rec_mark_start = true, rec_wrap_repeat = true, rec_wrap_if = true,
  rec_wait = true, rec_bp_start = true, rec_bp_end = true, rec_stop = true }) do
  H[name] = recCommand
end

-- The text of an internal error. "Terminated" (ctrl+T), and what deps.fatal(err) claims
-- (tests: a simulated power loss), are raised again so they still stop the program.
local function internal(self, err)
  if err == "Terminated" or (self.fatal and self.fatal(err)) then
    error(err, 0)
  end
  return text(err)
end

-- Handles one message ep:accept let through (paired sender, not a repeat). A handler that
-- throws is answered with the refusal internal (detail: the error) and the service goes on.
function Service:handle(from, msg)
  local h = H[msg.type]
  if h then
    local ok, err = pcall(h, self, from, msg)
    if not ok then
      local detail = internal(self, err)
      pcall(refuse, self, from, msg, "internal", { detail = detail })
    end
  end
end

-- Work -----------------------------------------------------------------------------------

function Service:runJob(item)
  local ctx = self:jobCtx()
  if not item.stationary then
    self.mapDirty = true
  end
  local ok, f
  if item.resume then
    ok, f = route_job.resume(ctx)
  else
    ok, f = route_job.run(ctx, item.name, item.inputs, { id = item.id, startedBy = item.from })
  end
  self:saveMap(true)
  self:finish(item, ok, f)
end

function Service:runHome(item)
  self.mapDirty = true
  local ok, f = route_travel.travelTo(self:jobCtx(), HOME, {})
  if ok then
    -- Arriving confirms the pose only when the landmark is there; a mismatch is reported.
    local dock = self.pose:dock()
    local good, why = self.pose:rezero(route_pose.facingToCompass(dock.compass, 0))
    if not good then
      ok, f = false, { reason = why == "no_landmark" and "landmark_mismatch" or why }
    end
  end
  self:saveMap(true)
  self:finish(item, ok, f)
end

-- Refuels from the turtle's inventory to cfg.fuelTarget (route_steps.refuelTo, no fuel place).
-- What a saved job still needs is kept (route_supply.keepCaps); the result is not added to results.dat, so a
-- stopped job's Last row stays.
function Service:runRefuel(item)
  local r = { ctx = self:jobCtx(), cfg = self.cfg, lib = self.lib }
  local saved = self:savedJob()
  local p = saved and route_library.prepare(self.lib, saved.job, saved.inputs, self.cfg, self.pose:dock())
  if p then
    r.steps = p.steps
    r.keepCaps = function()
      return route_supply.keepCaps(r)
    end
  end
  local ok, f = route_steps.refuelTo(r, self:fuelTarget(), false)
  self.current = nil
  self.abortFlag, self.pauseFlag = false, false -- an abort of the refuel ends with it
  self:redraw()
  return ok, f
end

-- Boot: a saved stationary job resumes first (it needs no pose); then the pose is
-- recovered; a saved moving job resumes once the pose is known, else after a re-zero.
function Service:boot()
  local st = self:savedJob()
  local stationary = false
  -- A paused job waits for a resume command, also after a reboot.
  local paused = st ~= nil and st.paused == true
  if st then
    local p = route_library.prepare(self.lib, st.job, st.inputs, self.cfg, self.pose:dock())
    stationary = p and p.stationary or false
  end
  -- A run acked before a reboot that never started and left no job state: report it.
  self.results:reconcile(st and st.id, self:secs())
  if st and stationary and not paused then
    self:runJob(resumeItem(self, st))
    st = nil
  end
  local _, detail = self.pose:recover()
  -- A verdict that could not be saved leaves the journal pending: the pose is not settled.
  -- Its save is retried (bounded; recover() keeps the verdict) in case the failure was a one-off.
  local attempt = 0
  while detail and detail.saveFailed and attempt < M.RECOVER_RETRIES do
    attempt = attempt + 1
    self.recoverRetry = attempt
    self:redraw()
    self.sleep(M.RECOVER_RETRY_DELAY)
    _, detail = self.pose:recover()
  end
  self.recoverRetry = nil
  local settled = not (detail and detail.saveFailed)
  self.recoverSaveFailed = not settled or nil
  self.poseChecked = settled
  self:redraw()
  if st and not paused then
    if settled and self.pose:known() then
      self:runJob(resumeItem(self, st))
    else
      self.pendingResume = true
    end
  end
end

-- Runs one queued item; an internal error ends it (failed, reason internal) and the
-- worker goes on.
function Service:runWork(item)
  local ok, err = pcall(self.runItem, self, item)
  if ok then
    return
  end
  local detail = internal(self, err)
  if item.kind == "rec" then
    pcall(refuse, self, item.from, item.msg, "internal", { detail = detail })
  elseif self.current and item.kind ~= "boot" then
    self:saveMap(true)
    pcall(self.finish, self, item, false, { reason = "internal", detail = detail })
  elseif item.kind == "boot" and self.current then
    pcall(self.finish, self, { id = self.current.id, name = self.current.name, from = self.current.from }, false,
      { reason = "internal", detail = detail })
  end
  if item.kind == "boot" and not self.poseChecked then
    -- Boot recovery never finished: the pose is unknown (never "pending" forever), so a
    -- re-zero at the dock works.
    pcall(self.pose.giveUp, self.pose, "boot_error")
    self.poseChecked = true
  end
  self.current = nil
  self:redraw()
end

function Service:runItem(item)
  if item.kind == "boot" then
    self:boot()
  elseif item.kind == "job" then
    self:runJob(item)
  elseif item.kind == "home" then
    self:runHome(item)
  elseif item.kind == "refuel" then
    self:runRefuel(item)
  elseif item.kind == "rec" then
    local data = self.recorder:handle(item.msg)
    self:saveMap(false)
    self:reply(item.from, item.msg, data)
    self:redraw()
  end
end

-- Runs everything queued (tests; the program uses work()).
function Service:drain()
  while #self.queue > 0 do
    self:runWork(table.remove(self.queue, 1))
  end
end

-- Runs queued work until shutdown(); idle it blocks in os.pullEvent for the work event.
function Service:work()
  while self.running do
    local item = table.remove(self.queue, 1)
    if item then
      self:runWork(item)
    elseif self.restartFlag then
      self.restartFlag = false
      self:reboot()
    else
      self.pullEvent(M.WORK_EVENT)
    end
  end
end

-- Answers messages until shutdown(); idle it blocks in rednet.receive.
function Service:serve()
  while self.running do
    local from, raw = self.ep:receive()
    if from then
      -- accept can throw (a pairing save that fails): the serve loop goes on.
      local ok, msg, why = pcall(self.ep.accept, self.ep, from, raw)
      if not ok then
        internal(self, msg)
        msg, why = nil, nil
      end
      if msg then
        self:handle(from, msg)
      elseif why == "handled" then
        self:redraw() -- a pairing may have changed the screen
      end
    end
  end
end

-- Commands (net_lib, route_commands) ----------------------------------------------------
-- Each returns ok, text (the reply line, at most 64 bytes). None moves the turtle itself: they set a flag or
-- queue work, and the work loop acts.

M.FUEL_TARGET = 1000
M.MAX_FUEL_TARGET = 100000

-- The refuel command's target: cfg.fuelTarget, a whole number 0..MAX_FUEL_TARGET (else the default).
function Service:fuelTarget()
  local n = self.cfg.fuelTarget
  if not (isInt(n) and n >= 0 and n <= M.MAX_FUEL_TARGET) then
    return M.FUEL_TARGET
  end
  return n
end

-- Queues work started on the turtle itself (no pocket to ack): the turtle is busy at once.
function Service:queueLocal(item)
  item.id = "cmd-" .. string.format("%.0f", self:secs() * 1000)
  self.current = { kind = item.kind, id = item.id, name = item.name, step = 0, text = "queued" }
  self.abortFlag, self.pauseFlag = false, false
  self.queue[#self.queue + 1] = item
  self.queueEvent(M.WORK_EVENT)
  self:redraw()
end

-- Text when new work cannot start now, or nil.
function Service:busyText()
  if self.question then
    return "Answer the facing question first" -- opens during boot, so it is checked first
  elseif not self.poseChecked then
    return "Still starting up"
  end
  local reason = self:blocked()
  if reason == "busy" then
    return "Pause first"
  elseif reason == "restarting" then
    return "Restarting"
  elseif reason then
    return "Stop recording first"
  end
  return nil
end

function Service:pause()
  local c = self.current
  if c and c.kind == "job" and not self.abortFlag then
    if self.pauseFlag then
      return true, "Already pausing"
    end
    self.pauseFlag = true
    self.queueEvent(route_job.PAUSE_EVENT) -- wakes an event-only wait at once
    return true, "Pausing " .. text(c.name)
  end
  local saved = self:savedJob()
  if not c and saved and saved.paused then
    return false, "Already paused"
  end
  return false, "No job is running"
end

function Service:resume()
  local busy = self:busyText()
  if busy then
    return false, busy == "Pause first" and "A job is running" or busy
  end
  local saved = self:savedJob()
  if not saved then
    return false, "No job to resume"
  elseif self.pendingResume then
    return false, "Waiting for the pose"
  end
  local why = self:resumeBlock(saved)
  if why then
    return false, why == "no_dock" and "No dock set up" or "Pose not known"
  end
  self.queue[#self.queue + 1] = resumeItem(self, saved)
  self.queueEvent(M.WORK_EVENT)
  self:redraw()
  return true, "Resuming " .. text(saved.job)
end

function Service:goHome()
  local busy = self:busyText()
  if busy then
    return false, busy
  elseif not self.pose:dock() then
    return false, "No dock set up"
  elseif self:poseState() ~= "known" then
    return false, "Pose not known"
  end
  self:queueLocal({ kind = "home", name = "home" })
  return true, "Going home"
end

function Service:refuel()
  local busy = self:busyText()
  if busy then
    return false, busy
  end
  local level, target = self.turtle.getFuelLevel(), self:fuelTarget()
  if level == "unlimited" then
    return true, "Fuel is unlimited"
  elseif level >= target then
    return true, "Fuel is already " .. level
  end
  self:queueLocal({ kind = "refuel", name = "refuel" })
  return true, "Refuelling to " .. target
end

-- Asks for a reboot; work() does it when nothing is running. Refused while anything runs, and when a reboot
-- would not bring the service back (no startup file of ours).
function Service:requestRestart()
  if self.canRestart and not self.canRestart() then
    return false, "Run route_turtle install first"
  end
  local busy = self:busyText()
  if busy then
    return false, busy
  end
  self.restartFlag = true
  self.queueEvent(M.WORK_EVENT)
  return true, "Restarting"
end

function Service:reboot()
  self:saveMap(true)
  if self.restart then
    self.restart()
  elseif os.reboot then
    os.reboot()
  end
end

-- Dock setup from the turtle screen.
function Service:setupDock(compass, landmarkDir, world)
  local ok, err = self.pose:setupDock(compass, landmarkDir, world)
  if ok then
    self.poseChecked = true
    self.mapDirty = true
    self:saveMap(true)
    self:redraw()
  end
  return ok, err
end

-- The turtle's fuel limit (a number, or "unlimited"), nil when the turtle cannot say.
function Service:fuelLimit()
  if type(self.turtle.getFuelLimit) == "function" then
    return self.turtle.getFuelLimit()
  end
  return nil
end

-- What the turtle screen shows.
function Service:view()
  local ps = self:poseState()
  local pose = self.pose:get()
  local dock = self.pose:dock()
  return {
    label = self.label, code = self.ep:pairingCode(), paired = #self.ep:pairedIds(), poseState = ps,
    pose = pose, compass = pose and dock and route_pose.facingToCompass(dock.compass, pose.f) or nil,
    dock = dock, job = self:jobSummary(), last = self.results:newest(), recording = self.recorder:active(),
    question = self.question, saved = not self.current and savedSummary(self:savedJob()) or nil,
    recoverRetry = self.recoverRetry, recoverSaveFailed = self.recoverSaveFailed,
    pendingResume = self.pendingResume, fuel = self.turtle.getFuelLevel(), fuelLimit = self:fuelLimit(), mapCells = self.map:count(),
    mapFull = self.map:full(),
  }
end

-- On stop: keep what changed; work() and serve() return at their next wake-up.
function Service:shutdown()
  self.running = false
  return self:saveMap(true)
end

return M
