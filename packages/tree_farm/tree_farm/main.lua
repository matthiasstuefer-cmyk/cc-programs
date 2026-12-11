-- tree_farm.main: what the program does around the cycle. Spec: "Cycle" (start), "Saved state and recovery",
-- "Status screen", "Commands". Every user-visible line comes from tree_farm.status (MESSAGES, statusText, noticeText,
-- model); this file only decides when to show what.
--
--   run(args, deps)   config (written with defaults when missing), state, pose, the species and rig when one is locked,
--                     recovery.resume, preflight, then cycle.step alongside ui_lib's board loop. Every pass ends
--                     with one env.sleep, which updates the fuel notice and board before polling.
--   status(deps)      prints the saved state like the screen shows it; no turtle action
--   reset(deps)       at home only: forgets the species and the saved chop, clears status and notices
--   unpair(deps)      clears net_lib's trust file and prints how many computers it held
--   install(force)   startup.lua (README "Installing in game")
--
-- deps (all optional, default to the CC globals; tests inject them): turtle, peripheral, sleep, clock, term, boardEnv, print,
-- paths = { cfg, state, pose }, maxSteps (stop the loop after that many passes; nil = forever), presence (a net_lib
-- presence from the entry program, started here once startup succeeded and handed to ui_lib's board, which feeds it the screen and its rednet events; refresh
-- adds the status code and fuel with presence:set, whose failures are caught).
--
-- Preflight (spec): only where the turtle stands at home with a known pose (after a reboot in the middle of a chop it
-- is in the tree, and the chest below is not there to see). No inventory below is fatal: the status says no_chest, the
-- loop only re-checks the chest at every poll, and nothing is ever dropped. Not fatal, saved as notices: a block above
-- (trees may not grow), no collector behind (2x2: no top-up; 1x1: a reboot in a chop may leave the turtle lost), fuel
-- below the chop minimum (re-evaluated after every pass, so it clears itself).
local abort = require("tree_farm.abort")
local config = require("tree_farm.config")
local cycle = require("tree_farm.cycle")
local inventory = require("tree_farm.inventory")
local recovery = require("tree_farm.recovery")
local rig = require("tree_farm.rig")
local species = require("tree_farm.species")
local status = require("tree_farm.status")
local corePose = require("turtle_lib.pose")
local stateFile = require("turtle_lib.state")
local util = require("turtle_lib.util")
local board = require("ui_lib.board")
local commands = require("tree_farm.commands")
local pair_prompt = require("ui_lib.pair_prompt")
local text = require("ui_lib.text")

local M = {}

M.PATHS = { cfg = "/tree_farm.cfg", state = "/tree_farm.dat", pose = "/tree_farm.pose" }
M.PACKAGE = "tree_farm"
M.STARTUP_FILE = "startup.lua"
M.STARTUP_MARK = "-- tree_farm startup"
M.STATE_VERSION = cycle.STATE_VERSION

local MSG = status.MESSAGES
local HOME_POSE = { x = 0, y = 0, z = 0, f = 0 }

-- Installer and startup.lua ----------------------------------------------------------------------------------------

-- Writes startup.lua (first line the mark, then shell.run("tree_farm")); a startup.lua whose first line is not the
-- mark is kept unless force.
function M.install(force)
  if fs.exists(M.STARTUP_FILE) then
    local handle = fs.open(M.STARTUP_FILE, "r")
    local text = handle and handle.readAll() or ""
    if handle then
      handle.close()
    end
    if text:sub(1, #M.STARTUP_MARK + 1) ~= M.STARTUP_MARK .. "\n" and not force then
      print(MSG.startup_foreign)
      print(MSG.startup_keep)
      return
    end
  end
  local handle = fs.open(M.STARTUP_FILE, "w")
  if not handle then
    print(MSG.startup_cannot_write)
    return
  end
  handle.write(M.STARTUP_MARK .. "\nshell.run(\"" .. M.PACKAGE .. "\")\n")
  handle.close()
  print(MSG.installed)
end

-- Context and loading ----------------------------------------------------------------------------------------------

local function context(deps)
  deps = deps or {}
  local ctx = {
    turtle = deps.turtle or turtle,
    peripheral = deps.peripheral or peripheral,
    sleep = deps.sleep or sleep,
    clock = deps.clock or function() return os.epoch("utc") / 1000 end,
    term = deps.term or term.current(),
    boardEnv = deps.boardEnv,
    say = deps.print or print,
    paths = deps.paths or M.PATHS,
    maxSteps = deps.maxSteps,
    presence = deps.presence,
    trustFile = deps.trustFile, -- net_lib's trust file (default: net_lib.command.TRUST_FILE)
    reboot = deps.reboot or os.reboot,
    commandDeps = deps.commandDeps, -- tests: { command = module, env = net_lib env } for the command object
  }
  if not deps.sleep then
    ctx.sleep = function(seconds)
      return M.wait(ctx.env, seconds)
    end
  end
  return ctx
end

local function fileThere(path)
  return fs.exists(path) or fs.exists(path .. ".tmp")
end

-- cfg, or nil after saying why.
local function loadConfig(ctx)
  local wrote, why = config.write_defaults(ctx.paths.cfg)
  if wrote == false and why then
    ctx.say(why)
  end
  local cfg, err = config.load(ctx.paths.cfg)
  if not cfg then
    ctx.say(status.configError(err))
    return nil
  end
  return cfg
end

-- The saved state, a fresh one when there is no file; nil after saying why when the file is unusable. An unreadable
-- file would come back as the empty defaults of turtle_lib.state, so a missing version means unreadable here.
local function loadState(ctx)
  local path = ctx.paths.state
  if not fileThere(path) then
    return { version = M.STATE_VERSION }
  end
  local data = stateFile.load(path, {})
  if type(data.version) ~= "number" then
    ctx.say(string.format(MSG.state_unreadable, path))
    return nil
  end
  if data.version == 1 then
    data.version = M.STATE_VERSION
    data.plantDiag = nil -- version 1 cached a diagnosis at home, with no view of the affected spot
    return data, true
  end
  if data.version == 2 then
    data.version = M.STATE_VERSION
    -- Version 2 has no recorded refusal for a blocked spot. Its first retry re-diagnoses.
    if data.phase == "plant" and data.plantDiag and data.notices and data.notices.delivery_full then
      data.phase = "deliver" -- a completed chop might have parked before delivering its logs
    end
    return data, true
  end
  if data.version ~= M.STATE_VERSION then
    ctx.say(string.format(MSG.state_version, path, tostring(data.version), M.STATE_VERSION))
    return nil
  end
  return data
end

-- Pose data (sanitized): the file, or home when there is none. A missing pose file next to a state that already
-- chose a species means the position is unknown, not home.
local function loadPoseData(ctx, state)
  local path = ctx.paths.pose
  local raw
  if fileThere(path) then
    raw = stateFile.load(path, {})
  else
    raw = { v = 1, known = state.species == nil, pose = util.copy(HOME_POSE) }
  end
  local data, err = corePose.sanitize(raw, 1)
  if not data then
    ctx.say(string.format(MSG.pose_error, path, tostring(err)))
    return nil
  end
  return data
end

local function normalize(state)
  state.version = state.version or M.STATE_VERSION
  state.counters = state.counters or {}
  state.notices = state.notices or {}
end

local function poseHome(p)
  return p ~= nil and p.x == 0 and p.y == 0 and p.z == 0
end

-- The poll wait: seconds, but a net_lib command (the "tree_farm_command" event its handlers queue) ends it at once.
-- A command that came in while the farm was busy has set env.wake; the next wait returns at once and clears it.
function M.wait(env, seconds)
  if env.wake then
    env.wake = false
    return
  end
  local timer = os.startTimer(seconds)
  while true do
    local ev, id = os.pullEvent()
    if ev == "timer" and id == timer then
      return
    elseif ev == commands.EVENT then
      os.cancelTimer(timer)
      env.wake = false
      return
    end
  end
end

-- Screen -----------------------------------------------------------------------------------------------------------

local function poseLine(pose)
  local p = pose and pose:get()
  if not p then
    return MSG.pose_unknown
  end
  if poseHome(p) then
    return MSG.pose_home
  end
  return string.format(MSG.pose_away, -p.z, p.x, p.y)
end

-- The numbers the screen shows that are not in the state file. The sapling count asks the inventory (one call per
-- slot), so it is read only when the screen is redrawn, never at an unchanged poll.
local function view(ctx, state, cfg, record, pose, withSaplings, alwaysPose, furnaceInfo)
  local v = { species = state.species, size = state.size, phase = state.phase, status = state.status,
    notices = state.notices, trees = state.counters and state.counters.trees, pollSeconds = cfg.pollSeconds }
  if cfg.deliver == "charcoal" then
    v.furnace = require("tree_farm.furnace").status({ state = state, cfg = cfg, furnace = furnaceInfo })
  end
  local turtle = ctx.turtle
  if turtle then
    v.fuel = turtle.getFuelLevel()
    if record then
      v.floor = species.fuelFloor(record, state.size or record.size)
      if withSaplings then
        v.saplings = inventory.saplings(inventory.scan(turtle), record)
      end
    end
  end
  if alwaysPose or not (pose and poseHome(pose:get())) then
    v.pose = poseLine(pose)
  end
  if ctx.cmd then
    v.pair = ctx.cmd:pending()
    v.paired = #ctx.cmd.trust:list()
  end
  return v
end

-- What changes the screen except the sapling count (see view). By design the sapling count on the screen may lag until
-- the next redraw: reading it costs a call per slot, and the wait loop must stay at one inspect and one sleep per poll.
local function screenKey(v)
  return textutils.serialize({ species = v.species, size = v.size, phase = v.phase, status = v.status, notices = v.notices,
    trees = v.trees, furnace = v.furnace, fuel = v.fuel, floor = v.floor, pose = v.pose,
    pair = v.pair and { id = v.pair.id, expires = v.pair.expires }, paired = v.paired })
end

-- Allow / Deny while a pair request waits, "Unpair all" (armed by a second tap) while computers are paired; false
-- when there is neither.
local function pairButtons(ctx, v)
  local cmd = ctx.cmd
  if not cmd then
    return false
  end
  local list = pair_prompt.boardButtons(cmd) or {}
  if (v.paired or 0) > 0 then
    list[#list + 1] = { label = "Unpair all", role = "bad", confirm = true, fn = function()
      local n = #cmd.trust:list()
      local ok = cmd:unpairAll()
      -- the answer is a toast (it goes by itself), the list on screen follows the trust file
      ctx.board:toast(ok and string.format(MSG.unpair_board_done, n) or MSG.unpair_board_failed)
      ctx.redraw()
    end }
  end
  return #list > 0 and list or false
end

-- lite: called from outside the work loop (a pair event, an unpair): no sapling scan, the last count stays.
local function refresh(ctx, env, lite)
  local record = env.record
  local v = view(ctx, env.state, env.cfg, record, env.pose, false, false, env.furnace)
  if ctx.saveError then
    v.status = { code = "save_failed", detail = {} }
  end
  local key = screenKey(v)
  if key == ctx.lastKey then
    return
  end
  ctx.lastKey = key
  if record then
    if not lite then
      ctx.saplings = inventory.saplings(inventory.scan(ctx.turtle), record)
    end
    v.saplings = ctx.saplings
  end
  local model = status.model(v)
  model.buttons = pairButtons(ctx, v)
  ctx.board:set(model)
  if ctx.presence then
    abort.call(ctx.presence.set, ctx.presence, status.presenceStatus(v, { fuel = v.fuel }))
  end
end

-- Preflight --------------------------------------------------------------------------------------------------------

local function notice(env, code, detail)
  if status.notice(env.state, code, detail) then
    env.saveState()
  end
end

-- The chop minimum of the cycle: the notice follows the fuel level and clears itself.
local function fuelNotice(env)
  local fuel = env.turtle.getFuelLevel()
  if fuel ~= "unlimited" and fuel < cycle.START_MIN then
    notice(env, "low_fuel_start", { need = cycle.START_MIN, species = env.state.species })
  else
    notice(env, "low_fuel_start", nil)
  end
end

-- true when running is unsafe (no chest below). Only judges a turtle at home with a known pose.
local function preflight(ctx, env)
  local p = env.pose:get()
  if not poseHome(p) then
    return false
  end
  local state = env.state
  if not inventory.chestBelow(env.turtle, env.peripheral) then
    if not ctx.chestMissing then
      ctx.say(MSG.preflight_no_chest)
      ctx.chestMissing = true
    end
    if status.set(state, "no_chest", {}) then
      env.saveState()
    end
    return true
  end
  ctx.chestMissing = nil
  if state.status and state.status.code == "no_chest" then
    state.status = nil
    env.saveState()
  end
  local blocked = env.turtle.inspectUp()
  notice(env, "block_above", blocked and {} or nil)
  fuelNotice(env)
  return false
end

-- Start -------------------------------------------------------------------------------------------------------------

-- Builds the env of tree_farm.cycle from the files. nil after saying why.
local function start(ctx)
  if not ctx.turtle then
    ctx.say(MSG.no_turtle)
    return nil
  end
  local cfg = loadConfig(ctx)
  local state, migrated
  if cfg then
    state, migrated = loadState(ctx)
  end
  local poseData = state and loadPoseData(ctx, state)
  if not poseData then
    return nil
  end
  normalize(state)
  local pose = assert(recovery.newPose(ctx.paths.pose, { turtle = ctx.turtle }, poseData))
  local env
  local function saveState()
    local ok, err = stateFile.save(ctx.paths.state, state)
    ctx.saveError = (not ok) and tostring(err) or nil
    return ok
  end
  env = {
    turtle = ctx.turtle, peripheral = ctx.peripheral, cfg = cfg, state = state, pose = pose,
    saveState = saveState, clock = ctx.clock,
    sleep = function(seconds)
      if not ctx.chestMissing then
        fuelNotice(env)
      end
      refresh(ctx, env)
      ctx.sleep(seconds)
    end,
    makeRig = function(record, size)
      return rig.new({ turtle = ctx.turtle, pose = pose, cfg = cfg, record = record, size = size, state = state,
        saveState = saveState, peripheral = ctx.peripheral })
    end,
  }
  env.redraw = function() refresh(ctx, env) end
  if not fileThere(ctx.paths.pose) then
    pose:save()
  end
  if migrated or not fileThere(ctx.paths.state) then
    saveState()
  end
  return env
end

-- Loop ---------------------------------------------------------------------------------------------------------------

local function work(ctx, env)
  if env.state.species then
    local ok = cycle.restore(env) -- sets env.rig, env.record; a failure shows as the status of the first step
    if ok then
      recovery.resume(env.rig, env.state, { saveState = env.saveState, redraw = function()
        refresh(ctx, env)
        -- Show the recovery status before the search first touches the turtle.
        ctx.board:redraw()
      end })
    end
  end
  local halted = preflight(ctx, env)
  ctx.started = true -- net_lib commands are answered from here on ("Starting up" before)
  local steps = 0
  while not ctx.maxSteps or steps < ctx.maxSteps do
    steps = steps + 1
    cycle.restartNow(env) -- also while halted: a stopped farm must still be restartable
    if halted then
      env.sleep(env.cfg.pollSeconds)
      -- only the chest is looked at while halted; the full preflight runs again when it is back
      if inventory.chestBelow(env.turtle, env.peripheral) then
        halted = preflight(ctx, env)
      end
    else
      cycle.step(env)
    end
  end
end

function M.run(_, deps)
  local ctx = context(deps)
  local env = start(ctx)
  if not env then
    return -- "Cannot start": the presence was never started, so the farm never shows up on rednet (no ok, no bye)
  end
  -- Start the presence only now that config, state and pose are valid, still before the first wait, so a Terminate
  -- right away finds the modem open and sends its bye. Starting opens the modem and sends the first announcement.
  if ctx.presence and ctx.presence.start then
    abort.call(ctx.presence.start, ctx.presence)
  end
  ctx.env = env
  ctx.board = board.new({ title = M.PACKAGE, term = ctx.term, peripheral = ctx.peripheral, env = ctx.boardEnv, sound = false,
    presence = ctx.presence })
  ctx.redraw = function() refresh(ctx, env, true) end
  -- net_lib commands need the presence (it opens the modem) and net_lib.command; without either the farm runs as before.
  local workers = {
    function() ctx.board:loop() end,
    function() work(ctx, env) end,
  }
  if ctx.presence then
    local cmd = commands.new({
      env = env, ready = function() return ctx.started == true end,
      canRestart = function() return commands.canRestart(M.STARTUP_FILE, M.STARTUP_MARK) end,
    }, {
      presence = ctx.presence, trustFile = ctx.trustFile, env = (ctx.commandDeps or {}).env,
      command = (ctx.commandDeps or {}).command,
      onUnpair = function() ctx.redraw() end,
    })
    ctx.cmd = cmd
    if cmd then
      env.restart = function()
        abort.call(cmd.stop, cmd) -- a waiting pair request hears "timeout"
        abort.call(ctx.presence.stop, ctx.presence) -- the bye goes out
        ctx.reboot()
      end
      ctx.redraw()
      workers[#workers + 1] = function() cmd:run() end
      workers[#workers + 1] = function()
        -- a pair request arrives or ends: Allow / Deny and the notice follow it
        while true do
          os.pullEvent("net_lib_pair")
          ctx.redraw()
        end
      end
    end
  end
  -- Ctrl+T ("Terminated") must still stop the command server: a waiting pair request hears "timeout" at once.
  abort.finally(function()
    parallel.waitForAny(table.unpack(workers))
  end, function()
    if ctx.cmd then
      ctx.cmd:stop()
    end
  end)
end

-- Commands ---------------------------------------------------------------------------------------------------------

-- Pose as saved, without a pose object: data, or nil when the file is unusable.
local function savedPose(ctx, state)
  return loadPoseData(ctx, state)
end

-- tree_farm unpair: forgets every computer in net_lib's trust file and says how many. A running farm keeps its
-- list in memory until it is restarted.
function M.unpair(deps)
  local ctx = context(deps)
  local loaded, trust = abort.call(require, "net_lib.trust")
  if not loaded then
    ctx.say(MSG.no_net_lib_unpair)
    return
  end
  local file = ctx.trustFile
  if not file then
    local _, command = abort.call(require, "net_lib.command")
    file = type(command) == "table" and command.TRUST_FILE or "/.net_lib_trust.dat"
  end
  local list = trust.load(file)
  local n = #list:list()
  if n == 0 then
    ctx.say(MSG.unpair_none)
    return
  end
  local ok, why = list:clear()
  if not ok then
    ctx.say(string.format(MSG.unpair_failed, tostring(why), n))
    return
  end
  ctx.say(string.format(MSG.unpair_done, n))
end

function M.status(deps)
  local ctx = context(deps)
  local cfg = config.load(ctx.paths.cfg) or config.defaults()
  local state = loadState(ctx)
  if not state then
    return
  end
  normalize(state)
  local record = state.species and species.byKey(state.species)
  local data = savedPose(ctx, state)
  local fake = { get = function() return data and data.known and util.copy(data.pose) or nil end }
  local model = status.model(view(ctx, state, cfg, record, fake, true, true))
  ctx.say(model.title)
  ctx.say(model.status.text)
  for _, row in ipairs(model.rows) do
    ctx.say(row[1] .. ": " .. row[2])
  end
  ctx.say(model.noticePanel.heading)
  if #model.notices == 0 then
    ctx.say(model.noticePanel.empty)
  end
  for _, notice in ipairs(model.notices) do
    ctx.say("- " .. notice.text)
  end
end

local function sortedKeys(t)
  local list = {}
  for k in pairs(t or {}) do
    list[#list + 1] = k
  end
  table.sort(list)
  return list
end

local function hasChop(chop)
  return type(chop) == "table" and (chop.mode ~= nil or (chop.moves or 0) > 0 or #(chop.path or {}) > 0)
end

-- At home with a known pose: forgets the species and the saved chop, clears the status and the notices (and says what
-- it discarded). The counters and the measured log fuel stay. Anywhere else: refuses and changes nothing.
function M.reset(deps)
  local ctx = context(deps)
  local state = loadState(ctx)
  if not state then
    return
  end
  local nothing = not state.species and not hasChop(state.chop) and not state.status and next(state.notices or {}) == nil
  if nothing then
    ctx.say(MSG.reset_nothing)
    return
  end
  local data = savedPose(ctx, state)
  if not (data and data.known and poseHome(data.pose)) then
    ctx.say(MSG.reset_not_home)
    return
  end
  if state.species then
    ctx.say(string.format(MSG.reset_species, text.prettyName(state.species)))
  end
  if hasChop(state.chop) then
    local chop = state.chop
    ctx.say(string.format(MSG.reset_chop, tostring(chop.mode or "-"), tostring(chop.moves or 0), tostring(#(chop.path or {}))))
  end
  local cleared = {}
  if state.status then
    cleared[#cleared + 1] = tostring(state.status.code)
  end
  for _, code in ipairs(sortedKeys(state.notices)) do
    cleared[#cleared + 1] = code
  end
  if #cleared > 0 then
    ctx.say(string.format(MSG.reset_notices, table.concat(cleared, ", ")))
  end
  state.species, state.size, state.plane, state.phase, state.chop, state.status = nil, nil, nil, nil, nil, nil
  state.notices, state.plantDiag = {}, nil
  if not stateFile.save(ctx.paths.state, state) then
    ctx.say(MSG.reset_save_failed)
    return
  end
  ctx.say(MSG.reset_done)
end

return M
