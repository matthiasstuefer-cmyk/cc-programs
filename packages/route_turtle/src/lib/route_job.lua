-- Route turtle job interpreter: runs a validated job step by step and resumes it after a
-- reboot. A step is never skipped silently, an unfinished job never reports done, and
-- nothing acts on an unknown pose. Library, validation and the fuel estimate live in
-- route_library and are re-exported here; single-step executors live in route_steps.
--
-- Steps nest (repeat, if). The job state's path holds one step index per nesting level;
-- rounds[d], snaps[d] and branch[d] belong to the repeat, wait or if at path[d]. A
-- stationary job (route_library.isStationary) needs no pose: it never travels, never
-- estimates fuel and never checks the pose.
local route_library = require("src.lib.route_library")
local route_travel = require("src.lib.route_travel")
local route_cond = require("src.lib.route_cond")
local route_joblog = require("src.lib.route_joblog")
local route_steps = require("src.lib.route_steps")
local route_blocks = require("src.lib.route_blocks")
local route_shapes = require("src.lib.route_shapes")
local route_supply = require("src.lib.route_supply")
local route_blueprint = require("src.lib.route_blueprint")
local route_jobstate = require("src.lib.route_jobstate")
local route_fuel = require("src.lib.route_fuel")
local route_util = require("src.lib.route_util")
local state = require("turtle_lib.state")

local M = {}
M.VERSION = route_library.VERSION
M.JOB_FILE = "state/route/job.dat"
-- conditionPoll: seconds between checks of a polled condition (inventory, block, fuel, time).
M.DEFAULTS = { patternRetries = 5, patternWait = 1, conditionPoll = 2, maxSucks = 64 }
-- Failures that keep the job state so resume can continue once the cause is fixed.
-- resume_blocked: a resume could not travel back to where the job stopped (detail says why).
M.RESUMABLE = { inventory_full = true, target_full = true, unknown_pose = true, out_of_items = true,
  shape_low_fuel = true, resume_blocked = true, paused = true }
-- Whoever sets ctx.abort should queue this event, so an event-only wait wakes at once.
M.ABORT_EVENT = route_steps.ABORT_EVENT
-- A pause is an abort that keeps the job: whoever sets ctx.pausing queues this event too (it is the abort
-- event, so every wait that wakes for an abort wakes for a pause), and ctx.abort must also say true then.
M.PAUSE_EVENT = route_steps.ABORT_EVENT
-- Shortest condition poll: every polled wait and idle loop round really sleeps.
M.MIN_CONDITION_POLL = 0.5

M.loadLibrary = route_library.loadLibrary
M.saveLibrary = route_library.saveLibrary
M.migrate = route_library.migrate
M.validate = route_library.validate

local HOME = route_util.HOME
local copy = route_util.copy
local samePose = route_util.samePose
local prepare = route_library.prepare
local remainingMovesAt = route_library.remainingMovesAt

local function settings(cfg)
  local out = {}
  for _, defaults in ipairs({ route_library.DEFAULTS, M.DEFAULTS }) do
    for k, v in pairs(defaults) do
      out[k] = v
    end
  end
  for k, v in pairs(cfg or {}) do
    out[k] = v
  end
  out.conditionPoll = math.max(M.MIN_CONDITION_POLL, tonumber(out.conditionPoll) or M.DEFAULTS.conditionPoll)
  return out
end

local fail = route_steps.fail
local aborted = route_steps.aborted

local function save(r)
  local ok = r.save()
  if not ok then
    return fail("save_failed")
  end
  return true
end

local function manhattan(a, b)
  return math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs(a.z - b.z)
end

-- Travel with the job's permissions. A job leg keeps a fuel floor: after a detour it fails
-- low_fuel while the fuel left still covers the margin and the way from the goal to the
-- low-fuel divert target (the fuel place or home), so the divert can still run. The divert
-- itself (noAbort) travels without a floor.
local function travel(r, goal, noAbort)
  local ctx = r.ctx
  local reserve
  if noAbort then
    ctx = {}
    for k, v in pairs(r.ctx) do
      ctx[k] = v
    end
    ctx.abort = nil
  else
    reserve = r.cfg.fuelMargin + manhattan(goal, r.lib.places.fuel or HOME)
  end
  local ok, info = route_travel.travelTo(ctx, goal, { allowDig = r.job.allowDig == true,
    allowAttack = r.job.allowAttack == true, reserve = reserve })
  if ok then
    return true
  end
  return false, copy(info)
end

-- Single-step executors by step kind (goto and refuel travel are handled in exec).
local EXEC = {
  take = route_steps.take,
  drop = route_steps.drop,
  redstone = route_steps.redstone,
  wait = route_steps.wait,
  dig = route_steps.dig,
  place = route_steps.place,
  attack = route_steps.attack,
  equip = route_steps.equip,
  refuel = route_steps.refuel,
  craft = route_blocks.craft,
  select = route_blocks.select,
  transfer = route_blocks.transfer,
  keepFree = route_blocks.keepFree,
  dumpExcept = route_blocks.dumpExcept,
  use = route_blocks.use,
}

local poseNow = route_steps.poseNow
local flushLog = route_joblog.flush

-- Steps that act on the world; a loop round that ran one is not idle (attack counts
-- only when it hit, see route_steps.attack). transfer, keepFree and dumpExcept set
-- r.worked themselves when they moved or dropped something; select changes nothing.
local WORLD_ACTIONS = { dig = true, place = true, equip = true, redstone = true, craft = true, use = true }

-- Runs one non-pattern, non-control step. resume: it may have been interrupted by a reboot.
local function exec(r, s, resume)
  local pose, k = r.ctx.pose, s.k
  if not r.stationary then
    if not pose:known() then
      return fail("unknown_pose")
    end
    local travels = k == "goto" or (k == "refuel" and s.place)
    if resume and not travels and not samePose(pose:get(), r.st.at) then
      return fail("cannot_resume")
    end
  end
  if k == "goto" or (k == "refuel" and s.place) then
    local from = poseNow(r)
    local ok, f = travel(r, s.goal or r.lib.places[s.place])
    if not samePose(from, poseNow(r)) then
      r.worked = true -- the turtle moved: this loop round was not idle
    end
    if not ok or k == "goto" then
      return ok, f
    end
  elseif k == "note" then
    return route_joblog.note(r, s, resume)
  end
  local run = EXEC[k]
  if not run then
    return fail("unknown_step")
  end
  local ok, f = run(r, s, resume)
  if ok and WORLD_ACTIONS[k] then
    r.worked = true -- a world action: this loop round was not idle
  end
  local before = r.st.before
  if ok and (k == "take" or k == "drop") and before then
    local now = route_steps.countMatching(r.ctx.turtle, s.item)
    if (k == "take" and now > before.count) or (k == "drop" and now < before.count) then
      r.worked = true -- items moved: this loop round was not idle
    end
  end
  if (k == "take" or k == "drop") and (ok or not M.RESUMABLE[f.reason]) then
    -- A resumable failure logs nothing yet: the resumed step logs its whole count once.
    local logged, lf = route_joblog.transfer(r, s)
    if ok and not logged then
      return logged, lf
    end
  end
  return ok, f
end

-- Shape step: progress in st.shape (route_shapes), saved before every stop; result to progress.
local function runShape(r, s, resume)
  local st = r.st
  if not (resume and st.shape) then
    if resume and not samePose(poseNow(r), st.at) then
      return fail("cannot_resume")
    end
    st.shape = route_shapes.newProgress(s, poseNow(r))
    local ok, f = save(r)
    if not ok then
      return ok, f
    end
    if s.bp then -- a blueprint shows its material list before it starts
      r.progress(st.path[1], "blueprint " .. s.name .. " needs " .. route_blueprint.materialsText(s.bp), poseNow(r), copy(st.path))
    end
  end
  r.logSkipped = function(cell)
    route_joblog.skipped(r, cell)
  end
  local ok, res = route_shapes.run(r, s, st.shape)
  local out = ok and res or res.result
  r.progress(st.path[1], string.format("%s %s: dug %d, placed %d, skipped %d", s.k, ok and "done" or res.reason,
    out.dug, out.placed, #out.skipped), poseNow(r), copy(st.path), out)
  return ok, res
end

-- True while a pause (not an abort) is what stops the job.
local function pausing(r)
  return type(r.ctx.pausing) == "function" and r.ctx.pausing() == true
end

local function runPattern(r, s, resume)
  local pat = r.lib.patterns[s.name]
  local first = resume and r.st.patternStep or 1
  if not (resume and r.st.patternStep) and not samePose(r.ctx.pose:get(), r.lib.places[pat.place]) then
    return fail("not_at_pattern_place")
  end
  for j = first, #pat.steps do
    local again = resume and j == first and r.st.patternStep ~= nil and r.st.fresh ~= "pattern"
    if aborted(r) then
      if pausing(r) and not again and j > 1 then
        -- Paused before step j starts: the saved step j - 1 is finished. Resume starts step j fresh.
        r.st.patternStep, r.st.at, r.st.before, r.st.take, r.st.logged = j, nil, nil, nil, nil
        r.st.fresh = "pattern"
      end
      return fail("aborted", { patternStep = j })
    end
    if not again then
      r.st.fresh = nil
      r.st.patternStep, r.st.at, r.st.before, r.st.take, r.st.logged = j, r.ctx.pose:get(), nil, nil, nil
      local ok, f = save(r)
      if not ok then
        return ok, f
      end
    end
    local ps = pat.steps[j]
    local ok, f
    if ps.k == "move" then
      ok, f = route_steps.move(r, ps.op, again) -- exact: no dig, no detour
    else
      ok, f = exec(r, ps, again)
    end
    if not ok then
      f.patternStep = j
      return false, f
    end
  end
  return true
end

local runList

-- Condition env for the step at level d. own: "repeat" or "wait" when that step has its
-- own snapshot; otherwise the innermost enclosing repeat's (or the job start) applies.
local function condEnv(r, d, own)
  local st, loop = r.st, nil
  for e = d - 1, 1, -1 do
    if st.rounds[e] ~= nil then
      loop = e
      break
    end
  end
  local frame = own and st.snaps[d] or (loop and st.snaps[loop])
  local roundsAt = own == "repeat" and d or loop
  local env = route_steps.baseEnv(r)
  env.snap = frame and frame.blocks
  env.startedAt = frame and frame.at or st.startedAt
  env.rounds = roundsAt and st.rounds[roundsAt] or 0
  return env
end

-- Directions a repeat snapshots: its until condition's and those of the ifs in its body
-- (nested repeats take their own).
local function loopDirs(s, set)
  set = set or {}
  if s.untilCond then
    route_cond.snapDirs(s.untilCond, set)
  end
  local function walk(list)
    for _, c in ipairs(list or {}) do
      if c.k == "if" then
        route_cond.snapDirs(c.cond, set)
        walk(c.steps)
        walk(c.elseSteps)
      end
    end
  end
  walk(s.steps)
  return set
end

-- Drops the state of levels from d on (a new step starts at level d).
local function truncate(st, d)
  for lvl = #st.path, d, -1 do
    st.path[lvl] = nil
  end
  for _, t in ipairs({ st.rounds, st.snaps, st.branch }) do
    for lvl in pairs(t) do
      if lvl >= d then
        t[lvl] = nil
      end
    end
  end
end

local function yield(r)
  if type(r.ctx.yield) == "function" then
    r.ctx.yield()
  else
    os.queueEvent("route_yield")
    os.pullEvent("route_yield")
  end
end

-- After a round of a repeat: true when it is done, "more" to go on, or false, f when its
-- condition cannot be checked.
local function roundsDone(r, s, d)
  local st = r.st
  st.rounds[d] = st.rounds[d] + 1
  if s.maxRounds and st.rounds[d] >= s.maxRounds then
    return true
  end
  if s.untilCond then
    local v, err = route_cond.check(s.untilCond, condEnv(r, d, "repeat"))
    if v == nil then
      return fail(err)
    elseif v then
      return true
    end
  end
  return "more"
end

local function runRepeat(r, s, d, resume)
  local st = r.st
  local again = resume and st.path[d + 1] ~= nil
  local outer = r.worked
  while true do
    r.worked = false
    local ok, f = runList(r, s.steps, d + 1, again)
    local did = r.worked
    r.worked = outer or did
    again = false
    if not ok then
      return ok, f
    end
    local finished, ff = roundsDone(r, s, d)
    if finished ~= "more" then
      return finished, ff
    end
    truncate(st, d + 1)
    if did then
      yield(r) -- lets other coroutines run between busy rounds
    else
      -- The round neither waited nor moved items: sleep before the next one, so a loop
      -- that finds nothing to do costs a check per conditionPoll, not a busy spin.
      local paused, pf = route_steps.sleep(r, r.cfg.conditionPoll)
      if not paused then
        return paused, pf
      end
      r.worked = true
    end
  end
end

local function runIf(r, s, d, resume)
  local st = r.st
  if not (resume and st.branch[d]) then
    local v, err = route_cond.check(s.cond, condEnv(r, d))
    if v == nil then
      return fail(err)
    end
    st.branch[d] = v and "then" or "else"
    local ok, f = save(r)
    if not ok then
      return ok, f
    end
  end
  local list = st.branch[d] == "then" and s.steps or s.elseSteps
  if not list then
    return true
  end
  return runList(r, list, d + 1, resume and st.path[d + 1] ~= nil)
end

-- Fails low_fuel when the fuel left does not cover moves, the margin and the way home
-- (Manhattan distance from here to the low-fuel divert target: the fuel place or home).
local function fuelNeed(r, moves, err)
  local level = r.ctx.turtle.getFuelLevel()
  if level == "unlimited" then
    return true
  elseif not moves then
    return fail("no_estimate", { detail = err })
  end
  local home = manhattan(r.ctx.pose:get(), r.lib.places.fuel or HOME)
  local need = moves + r.cfg.fuelMargin + home
  if need > level then
    return fail("low_fuel", { need = need, fuel = level, home = home })
  end
  return true
end

-- Before each step: the rest of the job from here, with the remaining rounds of every
-- enclosing repeat (from its saved round count).
local function fuelCheck(r, d, steps, i, j)
  if r.ctx.turtle.getFuelLevel() == "unlimited" then
    return true
  end
  local frames, list = {}, r.steps
  for lvl = 1, d - 1 do
    local idx = r.st.path[lvl]
    frames[lvl] = { steps = list, i = idx, rounds = r.st.rounds[lvl] }
    local s = list[idx]
    list = (s.k == "if" and r.st.branch[lvl] == "else") and s.elseSteps or s.steps
  end
  frames[d] = { steps = steps, i = i }
  return fuelNeed(r, remainingMovesAt(r.lib, r.ctx.map, frames, r.ctx.pose:get(), j, true, r.now()))
end

-- Fresh state for step i at level d, saved before the step runs.
local function enter(r, s, d, i)
  local st = r.st
  truncate(st, d)
  st.path[d] = i
  st.patternStep, st.before, st.take, st.logged, st.shape, st.at = nil, nil, nil, nil, nil, poseNow(r)
  st.fresh = nil
  if s.k == "repeat" then
    st.rounds[d] = 0
    st.snaps[d] = { at = r.now(), blocks = route_cond.snapshotDirs(loopDirs(s), route_steps.baseEnv(r)) }
  elseif s.k == "wait" and s.untilCond then
    st.snaps[d] = { at = r.now(), blocks = route_cond.snapshot(s.untilCond, route_steps.baseEnv(r)) }
  end
  return save(r)
end

local function runStep(r, s, d, i, again)
  if again and r.st.fresh == "step" and d == #r.st.path then
    again = false -- paused before this step started: it begins afresh
  end
  if not r.stationary and not r.ctx.pose:known() then
    return fail("unknown_pose")
  end
  if aborted(r) then
    if pausing(r) and not again then
      -- Paused before step i enters: the saved path still names the finished step i - 1 (or nothing).
      -- Name step i and clear the finished step's fields; resume starts it fresh.
      local st = r.st
      truncate(st, d)
      st.path[d] = i
      st.patternStep, st.before, st.take, st.logged, st.shape, st.at = nil, nil, nil, nil, nil, nil
      st.fresh = "step"
    end
    return fail("aborted")
  end
  local ok, f
  if not r.stationary and s.k ~= "repeat" and s.k ~= "if" then
    local j = again and (s.k == "pattern" and r.st.patternStep or route_shapes.KINDS[s.k] and r.st.shape) or 1
    ok, f = fuelCheck(r, d, r.lists[d], i, j)
    if not ok then
      -- A started shape keeps its progress and the turtle stays parked (no divert).
      f.reason = (f.reason == "low_fuel" and type(j) == "table") and "shape_low_fuel" or f.reason
      return ok, f
    end
  end
  local st = r.st
  if again and (s.k == "repeat" or (s.k == "wait" and s.untilCond)) and not (st.snaps[d] and (s.k == "wait" or st.rounds[d])) then
    again = false -- its counters were never saved: start it afresh
  end
  if not again then
    ok, f = enter(r, s, d, i)
    if not ok then
      return ok, f
    end
  end
  r.progress(st.path[1], s.k .. " " .. tostring(s.place or s.name or s.job or s.dir or s.what or s.side or ""), poseNow(r), copy(st.path))
  if s.k == "repeat" then
    return runRepeat(r, s, d, again)
  elseif s.k == "if" then
    return runIf(r, s, d, again)
  elseif s.k == "pattern" then
    return runPattern(r, s, again)
  elseif route_shapes.KINDS[s.k] then
    return runShape(r, s, again)
  elseif s.k == "move" then -- a job-level move (e.g. a repeat's shift): digs only with allowDig
    return route_steps.move(r, s.op, again, { allowDig = r.job.allowDig == true, blocked = "move_blocked" })
  elseif s.k == "call" then -- the called job's resolved steps, one level deeper (route_call)
    return runList(r, s.steps, d + 1, again and st.path[d + 1] ~= nil)
  elseif s.k == "wait" and s.untilCond then
    return route_steps.waitFor(r, s.untilCond, condEnv(r, d, "wait"), s.timeout, r.st.snaps[d].at)
  end
  return exec(r, s, again)
end

-- Runs steps at level d; resume continues at the saved index of that level.
function runList(r, steps, d, resume)
  local from = resume and r.st.path[d] or 1
  r.lists[d] = steps
  for i = from, #steps do
    local ok, f = runStep(r, steps[i], d, i, resume and i == from)
    if not ok then
      if not f.path then
        f.path = { table.unpack(r.st.path, 1, d - 1) }
        f.path[d] = i
      end
      return ok, f
    end
  end
  return true
end

local function finish(r, ok, f)
  flushLog(r)
  if ok or not M.RESUMABLE[f.reason] then
    state.clear(r.file)
  else
    local dirty = f.reason == "paused" -- r.st.paused was set by pauseJob
    if not r.stationary and not r.st.trip and not r.st.stopAt and r.ctx.pose:known() then
      -- Where the job stopped: a resume travels back here first (a trip resumes on its own).
      r.st.stopAt = r.ctx.pose:get()
      dirty = true
    end
    if dirty and not r.save() then
      f.saveFailed = "job state"
    end
  end
  if ok then
    return true
  end
  return false, f
end

-- Ends the job away from its work: at the fuel place (refuelled) or home. A stationary
-- job just stops where it is.
local function divert(r, f, toFuel)
  if r.stationary then
    return finish(r, false, f)
  end
  local place = toFuel and r.lib.places.fuel
  r.progress(f.step, place and "going to the fuel place" or "going home", r.ctx.pose:get())
  local ok, info = travel(r, place or HOME, true)
  if not ok then
    f.divert = info.reason
  elseif place then
    local refuelled, rf = route_steps.refuelTo(r, f.need, true)
    if not refuelled then
      f.refuel = rf.reason
    end
  end
  return finish(r, false, f)
end

-- A pause: the job stays where it stands, its state kept with paused = true (saved by finish), so a
-- reboot does not resume it by itself. The caller (the service) resumes it on a command.
local function pauseJob(r, f)
  r.st.paused = true
  f.reason, f.paused = "paused", true
  return finish(r, false, f)
end

-- Resume of a job that stopped resumably away from where the player is (home, say):
-- travels back to the pose it stopped at (st.stopAt) with the job's permissions, after a
-- fuel check for the way there plus the margin and the way on to the divert target. A
-- failure is the resumable resume_blocked (detail: why), never cannot_resume.
local function backToStop(r)
  local at, here = r.st.stopAt, poseNow(r)
  if not here then
    return fail("unknown_pose")
  end
  if not samePose(here, at) then
    local level = r.ctx.turtle.getFuelLevel()
    if level ~= "unlimited" then
      local moves = route_fuel.pathMoves(r.ctx.map, here, at, r.now())
      if not moves then
        return fail("resume_blocked", { detail = "no_route" })
      end
      local need = moves + r.cfg.fuelMargin + manhattan(at, r.lib.places.fuel or HOME)
      if need > level then
        return fail("resume_blocked", { detail = "low_fuel", need = need, fuel = level })
      end
    end
    r.progress(r.st.path[1], "going back to where the job stopped", here)
    local ok, info = travel(r, at)
    if not ok then
      if info.reason == "aborted" or info.reason == "unknown_pose" then
        return false, info
      end
      return fail("resume_blocked", { detail = info.reason, block = info.block })
    end
  end
  r.st.stopAt = nil
  return save(r)
end

local function drive(r, resuming)
  -- A reboot during a supply/deposit trip: back to where the trip left from first; a job
  -- that stopped resumably: back to where it stopped.
  local ok, f = true, nil
  if resuming and r.st.trip then
    ok, f = route_supply.resume(r)
  elseif resuming and r.st.stopAt and not r.stationary then
    ok, f = backToStop(r)
  end
  if ok and not resuming and not r.stationary then
    -- The whole job up front, so a job that opens with an unaffordable repeat never starts.
    -- Nothing has run yet: it fails in place with the need (no divert).
    ok, f = fuelNeed(r, remainingMovesAt(r.lib, r.ctx.map, { { steps = r.steps, i = 1 } }, r.ctx.pose:get(), 1, true, r.now()))
    if not ok then
      f.path, f.step = { 1 }, 1
      return finish(r, false, f)
    end
  end
  if ok then
    ok, f = runList(r, r.steps, 1, resuming)
  end
  if ok then
    return finish(r, true)
  end
  f.path = f.path or copy(r.st.path)
  f.step = f.path[1]
  if r.ctx.noDivert then
    return finish(r, false, f) -- a recorded action fails where it stands (route_recorder)
  elseif f.reason == "aborted" then
    if type(r.ctx.pausing) == "function" and r.ctx.pausing() then
      return pauseJob(r, f)
    end
    return divert(r, f, false)
  elseif f.reason == "low_fuel" then
    return divert(r, f, true)
  end
  return finish(r, false, f)
end

local function newRun(ctx, p, st)
  local r = {
    ctx = ctx,
    lib = ctx.lib,
    job = p.job,
    steps = p.steps,
    stationary = p.stationary,
    travel = travel,
    lists = {},
    st = st,
    file = ctx.jobFile or M.JOB_FILE,
    cfg = settings(ctx.cfg),
    log = ctx.log,
    sleep = ctx.sleep or sleep,
    pullEvent = ctx.pullEvent or os.pullEvent,
    startTimer = ctx.startTimer or os.startTimer,
    cancelTimer = ctx.cancelTimer or os.cancelTimer,
    now = ctx.now or function()
      return os.epoch("utc") / 1000
    end,
    progress = type(ctx.progress) == "function" and ctx.progress or function() end,
  }
  r.save = function()
    return state.save(r.file, r.st, { stream = true })
  end
  r.keepCaps = function() -- what a refuel from the inventory must not burn (route_steps)
    return route_supply.keepCaps(r)
  end
  if not r.stationary then -- supply/deposit trips (route_supply), called by shapes and steps
    r.restock = function(needs, opts)
      return route_supply.restock(r, needs, opts)
    end
    r.unload = function(opts)
      return route_supply.unload(r, opts)
    end
  end
  return r
end

-- The dock record (world coordinates for goto { world }), when the pose has one.
local function dockOf(ctx)
  return ctx.pose and type(ctx.pose.dock) == "function" and ctx.pose:dock() or nil
end

local function jobExists(file)
  return fs.exists(file) or fs.exists(file .. ".tmp")
end

-- ctx: the route_travel ctx plus lib, progress = fn(topStepIndex, text, pose, path), jobFile?, log?
-- (route_log), abort?, sleep/now/pullEvent/startTimer/yield? (tests). A stationary job
-- needs only turtle and lib (plus peripheral/redstone for its conditions).
-- opts: { id, startedBy }; id also names the run in the transfer log.
-- Returns true, or false, { reason, step, path, patternStep?, ... }.
function M.run(ctx, jobName, inputs, opts)
  opts = opts or {}
  local file = ctx.jobFile or M.JOB_FILE
  if jobExists(file) then
    return fail("job_in_progress")
  end
  local p, err = prepare(ctx.lib, jobName, inputs, ctx.cfg, dockOf(ctx))
  if not p then
    return fail("rejected", { detail = err })
  end
  if not p.stationary and not (ctx.pose and ctx.pose:known()) then
    return fail("unknown_pose", { step = 1, path = { 1 } })
  end
  local r = newRun(ctx, p, nil)
  local startedAt = r.now()
  r.st = { v = M.VERSION, job = jobName, inputs = p.inputs, path = {}, rounds = {}, snaps = {}, branch = {},
    startedAt = startedAt, run = type(opts.id) == "string" and opts.id or ("run-" .. string.format("%.0f", startedAt * 1000)),
    id = opts.id, startedBy = opts.startedBy, fingerprint = p.fingerprint }
  return drive(r, false)
end

-- Continues the saved job after a reboot (pose recovered first by the caller).
function M.resume(ctx)
  local file = ctx.jobFile or M.JOB_FILE
  if not jobExists(file) then
    return fail("no_job")
  end
  local st = state.load(file)
  if not route_jobstate.valid(st, M.VERSION) then
    state.clear(file)
    return fail("bad_job_state")
  end
  local p, err = prepare(ctx.lib, st.job, st.inputs, ctx.cfg, dockOf(ctx))
  if not p then
    state.clear(file)
    return fail("rejected", { detail = err })
  end
  if route_library.migrateFingerprint(st.fingerprint) ~= p.fingerprint then
    -- The job (or a pattern it runs) changed: saved step indices may point elsewhere.
    -- The state is kept; cancel() discards it.
    return fail("cannot_resume", { detail = "job_changed" })
  end
  if not route_jobstate.pathFits(st, p.steps) then
    state.clear(file)
    return fail("rejected", { detail = "saved step out of range" })
  end
  local r = newRun(ctx, p, st)
  if st.paused and not p.stationary and not (ctx.pose and ctx.pose:known()) then
    return fail("unknown_pose") -- still paused: nothing is changed on disk
  end
  if st.paused then
    -- Running again: the state no longer says paused (a reboot from here on resumes it by itself).
    st.paused = nil
    local ok, f = save(r)
    if not ok then
      st.paused = true
      return ok, f
    end
  end
  return drive(r, true)
end

-- Discards the saved job state, e.g. a resumable job that cannot be continued.
function M.cancel(ctx)
  state.clear((ctx and ctx.jobFile) or M.JOB_FILE)
  return true
end

return M
