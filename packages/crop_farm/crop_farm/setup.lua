-- crop_farm.setup: the local, blocking dialogs: first setup, reconfigure and the position recovery the
-- board asks for. Nothing here trusts a file or a number by itself: a fresh state starts only from the
-- operator's explicit anchoring (the F3 position and facing of the dock, and a confirmation that the turtle
-- stands there), and work is enabled only after the marker on the left of the dock was really seen.
--
--   setup.run(command, deps, board) -> boolean       command "setup" | "reconfigure"; true when it finished
--   setup.recover(widgets, view, dock) -> Pose | nil, reanchor?   the F3 reading for service.hooks.recoverPose
--   setup.environment(deps) -> env                  the injectable CC APIs with their defaults (also main's)
--
-- setup: no config and no state -> the wizard; a saved lock without a config (an interrupted setup) -> it
-- continues only at that dock and size once the turtle verified its pose and the marker; a config without
-- any state (lost) -> fresh state only after the operator's F3 answer equals the saved dock and a
-- confirmation; both present -> nothing is changed.
-- reconfigure: the config is the edited one (another crop or size); the dock and marker saved with the work are
-- fixed. It needs a settled turtle at the verified dock with no saved action or repair; an unfinished pass
-- is dropped only after a confirmation. A failed write leaves the old lock on disk.
-- board: optional and unused (the dialogs draw on the terminal); a crash raised from here lands on app.run's
-- error screen.
local profiles = require("crop_farm.profiles")
local config = require("crop_farm.config")
local routeMod = require("crop_farm.route")
local journal = require("crop_farm.journal")
local nav = require("crop_farm.nav")
local widgetsLib = require("ui_lib.widgets")
local text = require("ui_lib.text")

local M = {}

-- Facing by number (turtle_lib: 0 = north, clockwise), as F3 words it.
M.FACINGS = { "north (-z)", "east (+x)", "south (+z)", "west (-x)" }
M.DEFAULT_MARKER = "minecraft:lapis_block"

-- Clear air has one source: qualification.air, injected as deps.isAir by main.withEvidence. Without it the farm
-- has no classifier and holds before any travel.

function M.environment(deps)
  deps = deps or {}
  local env = {
    turtle = deps.turtle or turtle,
    peripheral = deps.peripheral or peripheral,
    term = deps.term or term.current(),
    pullEvent = deps.pullEvent or os.pullEvent,
    startTimer = deps.startTimer or os.startTimer,
    cancelTimer = deps.cancelTimer or os.cancelTimer,
    queueEvent = deps.queueEvent or os.queueEvent,
    parallel = deps.parallel or parallel,
    cfgPath = deps.cfgPath or config.PATH,
    statePath = deps.statePath or journal.PATH,
    profileFor = deps.profileFor or function(key) return profiles.get(key) end,
    isAir = deps.isAir or nil,
    nowMs = deps.nowMs or function() return os.epoch("utc") end,
    say = deps.print or print,
    widgets = deps.widgets,
    boardEnv = deps.boardEnv,
    weakQualification = deps.weakQualification,
    updateLines = deps.updateLines,
  }
  -- What the journal, nav, depot and visit read as evidence: absent means "not established" (fail closed).
  env.journalDeps = {
    turtle = env.turtle, peripheral = env.peripheral, nowMs = env.nowMs,
    movementFuel = deps.movementFuel == true, markerUnique = deps.markerUnique == true,
    dockQualification = deps.dockQualification or {}, cropQualification = deps.cropQualification or {},
  }
  return env
end

local function there(path)
  return fs.exists(path) or fs.exists(path .. ".tmp")
end

local function widgetsOf(env)
  return env.widgets or widgetsLib.new(env.term, { pullEvent = env.pullEvent })
end

local function say(w, title, lines, role)
  w:notice(title, type(lines) == "table" and lines or { lines }, role)
end

local function whole(lo, hi)
  return function(v)
    if type(v) == "string" and string.find(v, "^%-?%d+$") then
      local n = tonumber(v)
      if profiles.safeInt(n) and (lo == nil or n >= lo) and (hi == nil or n <= hi) then return true end
    end
    if lo and hi then return false, "A whole number, " .. lo .. " to " .. hi .. "." end
    return false, "A whole number."
  end
end

local function facingIndex(answer)
  for i, label in ipairs(M.FACINGS) do
    if label == answer then return i - 1 end
  end
  return nil
end

local function place(dock)
  return dock.x .. " " .. dock.y .. " " .. dock.z .. ", facing " .. M.FACINGS[dock.f + 1]
end

local function size(c)
  return c.length .. " x " .. c.rows
end

-- Steps for an F3 position and facing; returns { x, y, z, f } or nil when cancelled.
local function askPosition(w, title, what)
  local answers = w:steps(title, {
    { "Block X of " .. what .. " (F3)", prompt = { validate = whole() } },
    { "Block Y of " .. what .. " (F3)", prompt = { validate = whole() } },
    { "Block Z of " .. what .. " (F3)", prompt = { validate = whole() } },
    { "Facing of " .. what .. " (F3)", choices = M.FACINGS },
  })
  if not answers then return nil end
  return { x = tonumber(answers[1]), y = tonumber(answers[2]), z = tonumber(answers[3]), f = facingIndex(answers[4]) }
end

-- ---------------------------------------------------------------------------------------------
-- Position recovery

-- The operator's F3 reading of the turtle for the service: a pose in world coordinates and whether it is a
-- re-anchor at the marked dock. nil (and no change) when cancelled. The candidates are shown in F3 terms
-- (the saved route frame turned into world coordinates) so a reading can be compared by eye; the journal
-- decides whether the reading really is one of them.
function M.recover(w, view, dock)
  if type(w) ~= "table" or type(view) ~= "table" or type(dock) ~= "table" then error("setup.recover: needs widgets, view and dock", 2) end
  local lines = {}
  if type(view.row) == "number" and type(view.column) == "number" then
    lines[#lines + 1] = "Work kept: row " .. view.row .. ", col " .. view.column
  end
  local candidates = view.detail and view.detail.candidates
  if type(candidates) == "table" and #candidates > 0 then
    lines[#lines + 1] = "Turtle is at one of (F3):"
    for i, c in ipairs(candidates) do
      local world = journal.worldPose(dock, c)
      if world then lines[#lines + 1] = i .. ": " .. world.x .. " " .. world.y .. " " .. world.z .. " " .. M.FACINGS[world.f + 1]:match("^%a+") end
    end
  end
  lines[#lines + 1] = "Read x y z and facing in F3."
  local pick = w:menu("Recover position", { "Enter the F3 reading", "Re-anchor at the dock", "Cancel" },
    { lines = lines, digits = true })
  if pick == 1 then
    local reading = askPosition(w, "Recover position", "the turtle")
    if not reading then return nil end
    return reading, false
  elseif pick == 2 then
    local sure = w:confirm("Is the turtle on the dock cell, facing the first station, with " .. text.prettyName(dock.markerId)
      .. " on its left? Saved work and repairs are kept and walked to again.")
    if not sure then return nil end
    return { x = dock.x, y = dock.y, z = dock.z, f = dock.f }, true
  end
  return nil
end

-- ---------------------------------------------------------------------------------------------
-- Dock evidence

local function describeFailure(r)
  if r.code == "dock_marker" then
    local found = r.detail and r.detail.found
    return { "The block left of the dock is " .. (found and text.prettyName(found) or "not the marker")
      .. ". Fix the marker or the dock position, then run crop_farm setup again." }
  end
  return { "The dock check stopped (" .. tostring(r.code) .. "). Nothing was enabled." }
end

-- A journal and a nav at the dock for cfg: a new journal (fresh) or the one on disk. nil, lines.
local function open(env, cfg, profile, route, fresh)
  local j, why
  if fresh then
    j, why = journal.create(env.statePath, cfg, profile, route, env.journalDeps)
  else
    j, why = journal.open(env.statePath, cfg, profile, route, env.journalDeps)
  end
  if not j then return nil, { tostring(why) } end
  local nv, nwhy = nav.new({ journal = j, route = route, config = cfg, deps = env.journalDeps, isAir = env.isAir, noClearAir = env.isAir == nil })
  if not nv then return nil, { tostring(nwhy) } end
  return j, nil, nv
end

-- A state this run just created and never moved from the dock is removed again when the marker is not
-- there, so a typing error in the marker does not lock the farm to it.
local function discardFresh(env, j)
  local d = j.data
  if d.known and not d.pending and d.leg == nil and d.cell == 1 and d.pose.x == 0 and d.pose.y == 0
    and d.pose.z == 0 and d.pose.f == 0 then
    fs.delete(env.statePath)
    fs.delete(env.statePath .. ".tmp")
    return true
  end
  return false
end

-- ---------------------------------------------------------------------------------------------
-- First setup

local function wizard(w)
  local crops = profiles.keys()
  local labels = {}
  for i, key in ipairs(crops) do labels[i] = text.prettyName(key) end
  local limits = config.LIMITS
  say(w, "Crop farm setup", {
    "Stand the turtle on the dock cell, facing the first station.",
    "A delivery chest goes below it and a marker block on its left.",
    "Read the turtle's block position and facing from F3.",
  })
  local answers = w:steps("Crop farm setup", {
    { "Which crop?", choices = labels },
    { "Stations per row (1 to " .. limits.maxLength .. ")", prompt = { validate = whole(1, limits.maxLength), default = "8" } },
    { "Rows (1 to " .. limits.maxRows .. ")", prompt = { validate = whole(1, limits.maxRows), default = "1" } },
    { "Dock block X (F3)", prompt = { validate = whole() } },
    { "Dock block Y (F3)", prompt = { validate = whole() } },
    { "Dock block Z (F3)", prompt = { validate = whole() } },
    { "Dock facing (F3), the first station ahead", choices = M.FACINGS },
    { "Marker block id on the left of the dock", prompt = { default = M.DEFAULT_MARKER, validate = function(v)
      if profiles.validId(v) then return true end
      return false, "A block id such as minecraft:lapis_block."
    end } },
  })
  if not answers then return nil end
  local crop
  for i, label in ipairs(labels) do
    if label == answers[1] then crop = crops[i] end
  end
  return {
    crop = crop, length = tonumber(answers[2]), rows = tonumber(answers[3]),
    dock = { x = tonumber(answers[4]), y = tonumber(answers[5]), z = tonumber(answers[6]),
      f = facingIndex(answers[7]), markerId = answers[8] },
  }
end

-- Validates raw for its profile and compiles the route: cfg, profile, route, or nil and the reason.
local function build(env, raw)
  local profile, why = env.profileFor(raw.crop)
  if not profile then return nil, nil, nil, tostring(raw.crop) .. ": " .. tostring(why or "no profile") end
  local cfg, reason = config.validate(raw, profile)
  if not cfg then return nil, nil, nil, reason end
  local route, routeWhy = routeMod.compile(cfg, profile)
  if not route then return nil, nil, nil, routeWhy end
  return cfg, profile, route
end

-- The farm the saved lock describes (its crop, size and dock; the rest from `base`, else defaults): cfg, profile, route, or
-- nil and the reason. The route must still match the lock's fingerprint.
M.GENERIC_KEYS = { "pollSeconds", "fuelItems", "fuelMargin", "corePickup", "coreBoneMeal", "netStatus" }

function M.lockedFarm(env, locked, base)
  -- base: the loaded (edited) config. For the same crop every setting of it carries over (collector, seedKeep ...)
  -- and only the size and dock come from the lock; for another crop only the settings that apply to every crop
  -- carry over and the old crop's own defaults fill the crop-specific ones through the normalizer.
  local raw = {}
  if base and base.crop == locked.crop then
    for k, v in pairs(base) do raw[k] = v end
  else
    for _, k in ipairs(M.GENERIC_KEYS) do
      if base and base[k] ~= nil then raw[k] = base[k] end
    end
  end
  raw.crop, raw.length, raw.rows, raw.dock = locked.crop, locked.length, locked.rows, locked.dock
  local cfg, profile, route, why = build(env, raw)
  if not cfg then return nil, nil, nil, why end
  if route.fingerprint ~= locked.fingerprint then
    return nil, nil, nil, "The saved route no longer matches this pack's crop record."
  end
  return cfg, profile, route
end

-- A turn or move the journal cannot decide (a reboot inside the dock turn): the operator's F3 reading or
-- the dock re-anchor settles it, as on the board. true when the pose is decided.
local function settlePose(w, j, dock)
  local d = j.data
  if d.known and not d.pending then return true end
  local r = j:recoverPose()
  if r.kind == "ok" then return true end
  local candidates = r.detail and r.detail.candidates or j:candidates()
  local pose, reanchor = M.recover(w, { detail = { candidates = candidates } }, dock)
  if not pose then return false end
  local c = j:confirmPose(pose, reanchor)
  if c.kind == "error" and c.code == "stale_reading" then c = j:confirmPose(pose, reanchor) end
  if c.kind == "error" then
    say(w, "Position not settled", { "The reading was not accepted (" .. tostring(c.code) .. "). Nothing was enabled." }, "bad")
    return false
  end
  return true
end

local function finishDock(w, env, j, nv, fresh)
  local r = nv:verifyDock()
  if r.kind ~= "ok" then
    if fresh and r.code == "dock_marker" and discardFresh(env, j) then
      local lines = describeFailure(r)
      lines[#lines + 1] = "Nothing was saved."
      say(w, "Dock check failed", lines, "bad")
    else
      say(w, "Dock check failed", describeFailure(r), "bad")
    end
    return false
  end
  return true
end

local function summary(cfg)
  return text.prettyName(cfg.crop) .. " " .. size(cfg) .. ", dock " .. place(cfg.dock)
end

local function freshSetup(env, w)
  local raw = wizard(w)
  if not raw then return false end
  local cfg, profile, route, why = build(env, raw)
  if not cfg then
    say(w, "Setup refused", { tostring(why), "Nothing was saved." }, "bad")
    return false
  end
  local j, lines, nv = open(env, cfg, profile, route, true)
  if not j then
    say(w, "Setup refused", lines, "bad")
    return false
  end
  if not finishDock(w, env, j, nv, true) then return false end
  local saved, err = config.save(env.cfgPath, cfg)
  if not saved then
    say(w, "Config not saved", { "The dock is verified and the state is kept, but the config could not be written (" .. tostring(err)
      .. "). Run crop_farm setup again: it continues at the same dock and size." }, "bad")
    return false
  end
  say(w, "Setup done", { summary(cfg) .. ".", "Run crop_farm to start." })
  return true
end

-- A saved lock without a config: the setup continues only at that dock and size.
local function continueSetup(env, w)
  local locked, why = journal.readLocked(env.statePath)
  if not locked then
    say(w, "Setup refused", { tostring(why), "The files were kept." }, "bad")
    return false
  end
  local cfg, profile, route, reason = M.lockedFarm(env, locked)
  if not cfg then
    say(w, "Setup refused", { reason, "The files were kept." }, "bad")
    return false
  end
  local lines = { "An earlier setup was interrupted: " .. summary(cfg) .. "." ,
    "It can only continue at this dock and size, once the turtle is on the dock and sees its marker." }
  if not w:confirm(table.concat(lines, " ") .. " Continue?") then return false end
  local j, openLines, nv = open(env, cfg, profile, route, false)
  if not j then
    say(w, "Setup refused", openLines, "bad")
    return false
  end
  if not settlePose(w, j, cfg.dock) then return false end
  if not nv:atHome() then
    say(w, "Setup refused", { "The saved pose is not the settled dock cell. Put the turtle on the dock facing the first station and"
      .. " run crop_farm setup again. The files were kept." }, "bad")
    return false
  end
  if not finishDock(w, env, j, nv, false) then return false end
  local saved, err = config.save(env.cfgPath, cfg)
  if not saved then
    say(w, "Config not saved", { "The config could not be written (" .. tostring(err) .. "). Run crop_farm setup again." }, "bad")
    return false
  end
  say(w, "Setup done", { summary(cfg) .. ".", "Run crop_farm to start." })
  return true
end

-- A config without any state: a fresh state needs the operator's anchoring and the marker, never the config alone.
local function lostState(env, w)
  local cfg, why = config.load(env.cfgPath, env.profileFor)
  if not cfg then
    say(w, "Setup refused", { tostring(why), "Fix or delete the config; nothing was changed." }, "bad")
    return false
  end
  local profile = env.profileFor(cfg.crop)
  local route, routeWhy = routeMod.compile(cfg, profile)
  if not route then
    say(w, "Setup refused", { tostring(routeWhy) }, "bad")
    return false
  end
  if not w:confirm("The saved state of " .. summary(cfg) .. " is missing. Fresh state forgets any work left in the field"
    .. " (crops half cut, a repair). Start fresh at the dock?") then
    return false
  end
  local at = askPosition(w, "Dock position", "the turtle")
  if not at then return false end
  local dock = cfg.dock
  if at.x ~= dock.x or at.y ~= dock.y or at.z ~= dock.z or at.f ~= dock.f then
    say(w, "Setup refused", { "That is not the saved dock (" .. place(dock) .. "). Put the turtle on the dock first." }, "bad")
    return false
  end
  local j, lines, nv = open(env, cfg, profile, route, true)
  if not j then
    say(w, "Setup refused", lines, "bad")
    return false
  end
  if not finishDock(w, env, j, nv, true) then return false end
  say(w, "State restored", { "Fresh state at the verified dock for " .. summary(cfg) .. ".", "Run crop_farm to start." })
  return true
end

-- ---------------------------------------------------------------------------------------------
-- Reconfigure

local function reconfigure(env, w)
  local cfg, why = config.load(env.cfgPath, env.profileFor)
  if not cfg then
    say(w, "Reconfigure refused", { tostring(why), "Edit /crop_farm.cfg (crop, length, rows), then run reconfigure." }, "bad")
    return false
  end
  local locked, lockWhy = journal.readLocked(env.statePath)
  if not locked then
    say(w, "Reconfigure refused", { tostring(lockWhy), "The files were kept." }, "bad")
    return false
  end
  local d = cfg.dock
  local l = locked.dock
  if d.x ~= l.x or d.y ~= l.y or d.z ~= l.z or d.f ~= l.f or d.markerId ~= l.markerId then
    say(w, "Reconfigure refused", { "The dock and its marker are fixed by the saved work: " .. place(l) .. ", "
      .. text.prettyName(l.markerId) .. ". Put them back in the config; only the crop and size may change." }, "bad")
    return false
  end
  local newProfile = env.profileFor(cfg.crop)
  local newRoute, newWhy = routeMod.compile(cfg, newProfile)
  if not newRoute then
    say(w, "Reconfigure refused", { tostring(newWhy) }, "bad")
    return false
  end
  if newRoute.fingerprint == locked.fingerprint then
    say(w, "Nothing to reconfigure", { "The crop and size are the saved ones. Other settings apply at the next start." })
    return true
  end
  local oldCfg, oldProfile, oldRoute, oldWhy = M.lockedFarm(env, locked)
  if not oldCfg then
    -- A farm set up while the evidence was still gated holds the plain (unbound) profile: pinned evidence changed the
    -- fingerprint, nothing else. The same checks below (settled, verified, no open work) then rebind it.
    local plain = {}
    for k, v in pairs(env) do plain[k] = v end
    plain.profileFor = function(key) return profiles.get(key) end
    oldCfg, oldProfile, oldRoute = M.lockedFarm(plain, locked)
  end
  if not oldCfg then
    say(w, "Reconfigure refused", { oldWhy, "The files were kept." }, "bad")
    return false
  end
  local j, lines, nv = open(env, oldCfg, oldProfile, oldRoute, false)
  if not j then
    say(w, "Reconfigure refused", lines, "bad")
    return false
  end
  local data = j.data
  if not data.known or data.pending then
    say(w, "Reconfigure refused", { "The turtle does not know where it is. Start crop_farm and press Recover first (it runs the saved"
      .. " work on its old route until then); the saved work stays as it is." }, "bad")
    return false
  end
  if data.action ~= nil or data.resume ~= nil or data.leg ~= nil or data.budget ~= nil then
    say(w, "Reconfigure refused", { "A saved action or repair is still open. Let crop_farm finish it (or clear it with Recover),"
      .. " then reconfigure at a finished pass." }, "bad")
    return false
  end
  if not nv:atHome() then
    say(w, "Reconfigure refused", { "The turtle is not on the dock cell. Let the pass finish at the dock first." }, "bad")
    return false
  end
  local ready = nv:verifyDock()
  if ready.kind ~= "ok" then
    local failure = describeFailure(ready)
    failure[#failure + 1] = "Nothing was changed."
    say(w, "Reconfigure refused", failure, "bad")
    return false
  end
  local unfinished = not (data.phase == "home" and data.nextVisit == 1 and data.substep == "check")
  if unfinished and not w:confirm("A pass is unfinished. Reconfiguring drops it (cargo stays aboard, the field is not touched)."
    .. " Clear it?") then
    return false
  end
  local ok, reason = j:reconfigure(cfg, newProfile, newRoute)
  if not ok then
    say(w, "Reconfigure failed", { "The new lock could not be written (" .. tostring(reason) .. "); the saved work is intact,"
      .. " as the old lock or as the new one in its recoverable snapshot.",
      "The config says " .. summary(cfg) .. " but the saved work is " .. text.prettyName(locked.crop) .. " " .. size(locked)
      .. ": restore the old config to run the old work, or fix the cause and reconfigure again." }, "bad")
    return false
  end
  say(w, "Reconfigured", { summary(cfg) .. ".", "Run crop_farm to start." })
  return true
end

-- ---------------------------------------------------------------------------------------------

function M.run(command, deps, board)
  if command ~= "setup" and command ~= "reconfigure" then error("setup.run: command setup or reconfigure", 2) end
  local env = M.environment(deps)
  local w = widgetsOf(env)
  if type(env.turtle) ~= "table" then
    say(w, "Crop farm", { "crop_farm runs on a turtle." }, "bad")
    return false
  end
  if command == "reconfigure" then
    if not there(env.cfgPath) or not there(env.statePath) then
      say(w, "Reconfigure refused", { "There is no saved farm to reconfigure. Run crop_farm setup." }, "bad")
      return false
    end
    return reconfigure(env, w)
  end
  local haveConfig, haveState = there(env.cfgPath), there(env.statePath)
  if not haveConfig and not haveState then return freshSetup(env, w) end
  if not haveConfig then return continueSetup(env, w) end
  if not haveState then return lostState(env, w) end
  -- Both exist: setup never changes a saved farm.
  local cfg, why = config.load(env.cfgPath, env.profileFor)
  if not cfg then
    say(w, "Setup refused", { tostring(why), "Fix or delete the config; nothing was changed." }, "bad")
    return false
  end
  say(w, "Already set up", { summary(cfg) .. ".", "Edit the config and run crop_farm reconfigure to change the crop or size." })
  return false
end

return M
