-- crop_farm.main: the entry of the running program. It loads the saved farm (config, then the journal), makes
-- one ui_lib board, and runs the board and the service side by side with parallel.waitForAny under app.run, so
-- every start-up problem and every crash ends on the same board.
--
--   main.run(deps?) -> boolean       app.run's answer: true when it returned or was stopped, false after Quit.
--   main.pump(pull, state) -> pullEvent   the board's event source (see below)
--
-- deps (all optional; see setup.environment for the defaults): turtle, peripheral, term, pullEvent, startTimer,
-- cancelTimer, queueEvent, parallel, boardEnv (time, clock), requireNet(name) (default require; the test seam for
-- net_lib), netEnv (the net_lib presence environment, default the real one), cfgPath, statePath, profileFor(key), isAir(found,
-- detail), nowMs, print, widgets, updateLines() -> lines, autoRetry, and the evidence the farm may rely on:
-- movementFuel, markerUnique, dockQualification, cropQualification, weakQualification, qualification. Evidence
-- that is not given comes from deps.qualification (default crop_farm.qualification, pinned only for what the probes of
-- 2026-12-11 proved; the rest is closed): the farm then holds with a plain message instead of guessing.
--
-- The board's event pump: the board loop and the service run in two coroutines and a turtle call in one of
-- them can discard events the other would need, so every attach and detach seen by the board is forwarded
-- to the service's core cache (s:invalidateCore). While the local recovery widget has the terminal the
-- board sees nothing (it must not draw over the widget) and afterwards gets wake() and a redraw.
-- Board keys and buttons only queue a local intent (screen.new's queueAction); the service reads it through
-- hooks.takeAction at a safe yield, and the local wake event crop_farm_action ends its wait.
--
-- Network presence (config netStatus, on by default since 2026-12-11 and read once at start; with netStatus = false net_lib
-- is never loaded): one net_lib
-- presence, made under pcall, goes to the same board before app.run. The board feeds it every real model change
-- and the network events it sees; the screen adds only the program code. The presence is read-only: it never
-- reaches queueAction, the service or the turtle, and any failure of the library, the modem or a send leaves the
-- farm exactly as it runs without it.
local app = require("ui_lib.app")
local boardLib = require("ui_lib.board")
local widgetsLib = require("ui_lib.widgets")
local config = require("crop_farm.config")
local journal = require("crop_farm.journal")
local routeMod = require("crop_farm.route")
local nav = require("crop_farm.nav")
local service = require("crop_farm.service")
local screen = require("crop_farm.screen")
local setup = require("crop_farm.setup")
local installer = require("crop_farm.installer")

local M = {}

M.PROGRAM = "crop_farm"
M.STARTUP_MARK = "-- crop_farm startup"
M.MAX_PENDING = 8
M.SUSPENDED = "crop_farm_suspended"

-- The network events a presence needs (the board forwards the same four while it has the terminal).
local NET_EVENTS = { rednet_message = true, timer = true, peripheral = true, peripheral_detach = true }

-- The board's event source over `pull`. state = { service?, suspended?, presence? } is read at every event. While a
-- widget has the terminal the board sees nothing, so the pump hands the presence its events itself (protected: a
-- modem attached during local recovery is still found, and the screen is never involved).
function M.pump(pull, state)
  return function(...)
    local ev = table.pack(pull(...))
    local name = ev[1]
    if (name == "peripheral" or name == "peripheral_detach") and state.service and type(ev[2]) == "string" then
      state.service:invalidateCore(ev[2])
    end
    if state.suspended then
      local p = state.presence
      if p and NET_EVENTS[name] then pcall(p.handle, p, name, ev[2], ev[3], ev[4]) end
      return M.SUSPENDED
    end
    return table.unpack(ev, 1, ev.n)
  end
end

-- A saved-farm problem that is expected (no config, no state, damaged or future files, a config that no longer
-- fits the saved work): the board holds it with the operator's Retry, never the app's timed auto-retry, so an
-- unattended reboot waits for a person.
local function fault(heading, text, todo)
  return { heading = heading, text = text, todo = todo }
end

-- The saved farm: a context, or nil and the fault for the board.
local function load(env, lines)
  local finishOnly = false
  if type(env.turtle) ~= "table" then
    app.fail("No turtle", "crop_farm runs on a turtle.", "Run it on a turtle.")
  end
  local cfg, why = config.load(env.cfgPath, env.profileFor)
  if not cfg then
    return nil, fault("Config problem", tostring(why), "Fix " .. env.cfgPath .. " or run crop_farm setup, then press R.")
  end
  local profile, profileWhy = env.profileFor(cfg.crop)
  if not profile then return nil, fault("Unsupported crop", tostring(profileWhy), "Choose another crop in " .. env.cfgPath .. ".") end
  local route, routeWhy = routeMod.compile(cfg, profile)
  if not route then return nil, fault("Route problem", tostring(routeWhy), "Fix the length and rows in " .. env.cfgPath .. ".") end
  local j, openWhy = journal.open(env.statePath, cfg, profile, route, env.journalDeps)
  if not j then
    local code, rest = tostring(openWhy):match("^(%a+): (.*)$")
    if code == "locked" then
      -- The config was edited. Unfinished saved work (an undecided pose, a repair, a pass under way) still
      -- runs on the route it was saved with; the edited size waits for crop_farm reconfigure.
      local locked = journal.readLocked(env.statePath)
      local oldCfg, oldProfile, oldRoute
      if locked then oldCfg, oldProfile, oldRoute = setup.lockedFarm(env, locked, cfg) end
      if oldCfg then
        local oj = journal.open(env.statePath, oldCfg, oldProfile, oldRoute, env.journalDeps)
        local d = oj and oj.data
        if d and not (d.known and not d.pending and d.action == nil and d.resume == nil and d.leg == nil and d.budget == nil
          and d.phase == "home" and d.nextVisit == 1) then
          cfg, profile, route, j = oldCfg, oldProfile, oldRoute, oj
          finishOnly = true
          lines[#lines + 1] = "Config changed: finishing the saved work first, then run crop_farm reconfigure"
        end
      end
    end
    if not j then
      local todo
      if code == "locked" then
        todo = "After editing the config for another crop or size, run crop_farm reconfigure."
      elseif code == "missing" then
        todo = "Run crop_farm setup at the dock to start fresh state."
      end
      return nil, fault("Saved state: " .. (code or "problem"), rest or tostring(openWhy), todo)
    end
  end
  local nv, navWhy = nav.new({ journal = j, route = route, config = cfg, deps = env.journalDeps, isAir = env.isAir, noClearAir = env.isAir == nil })
  if not nv then return nil, fault("Navigation problem", tostring(navWhy)) end
  return { deps = env.journalDeps, config = cfg, profile = profile, route = route, journal = j, nav = nv, finishOnly = finishOnly }
end

-- Holds a fault on the board until the operator presses Retry (true) or Quit (false). Raises Terminated.
local function hold(env, board, f)
  local answer
  board:reset()
  board:onKey("r", function() answer = answer or "retry" end)
  board:onKey("q", function() answer = answer or "quit" end)
  local body = f.text
  if f.todo and f.todo ~= "" then body = body .. "\n" .. f.todo end
  board:set({
    state = "error",
    notices = { { heading = f.heading, text = body, role = "bad" } },
    hints = app.HINTS,
    buttons = {
      { label = "Retry", role = "good", fn = function() answer = answer or "retry" end },
      { label = "Quit", role = "bad", confirm = true, fn = function() answer = answer or "quit" end },
    },
  })
  board:redraw()
  board:wake()
  while not answer do
    local ev, a, b, c = env.pullEvent()
    if ev == "terminate" then error("Terminated", 0) end
    board:handle(ev, a, b, c)
  end
  board:reset(answer ~= "quit")
  return answer == "retry"
end

M.NET_MISSING = "net_lib is missing: run `install crop_farm` once more"

-- The farm's presence, or nil: netStatus must be true in a config that loads, the library must load and construct.
-- Every step is protected; a missing library says so in one line, the rest stays quiet.
local function makePresence(env, deps)
  local loaded, cfg = pcall(config.load, env.cfgPath, env.profileFor)
  if not loaded or type(cfg) ~= "table" or cfg.netStatus ~= true then return nil end
  local found, lib = pcall(deps.requireNet or require, "net_lib.presence")
  if not found or type(lib) ~= "table" or type(lib.new) ~= "function" then
    pcall(env.say, M.NET_MISSING)
    return nil
  end
  local made, p = pcall(lib.new, { program = M.PROGRAM, modems = "all", env = deps.netEnv })
  if not made or type(p) ~= "table" or type(p.fromBoard) ~= "function" or type(p.handle) ~= "function"
    or type(p.set) ~= "function" then
    return nil
  end
  return p
end

-- deps with the evidence the farm may rely on filled in from the qualification record (deps.qualification, default
-- the live crop_farm.qualification): every key the caller gives wins, so only the missing ones come from the
-- record. The live record is closed for no crop since round 4, so a bare main.run runs; a missing or withdrawn item holds before any work.
function M.withEvidence(deps)
  deps = deps or {}
  local live = require("crop_farm.qualification")
  local out = {}
  for k, v in pairs(live.depsOf(deps.qualification or live)) do out[k] = v end
  for k, v in pairs(deps) do out[k] = v end
  return out
end

function M.run(deps)
  deps = M.withEvidence(deps)
  local env = setup.environment(deps)
  -- The installer's start-up check runs once for the whole program, never again for an app retry.
  local lines
  if env.updateLines then lines = env.updateLines() else lines = app.updateLines(installer.call, M.PROGRAM) end

  local presence = makePresence(env, deps)
  local state = { suspended = false, presence = presence }
  local pending = {}
  local function queueAction(action, token)
    if #pending >= M.MAX_PENDING then return end
    pending[#pending + 1] = { action = action, token = token }
    env.queueEvent(service.WAKE_EVENT)
  end
  local function takeAction()
    local item = table.remove(pending, 1)
    if item then return item.action, item.token end
    return nil
  end

  local boardEnv = { queueEvent = env.queueEvent, startTimer = env.startTimer, cancelTimer = env.cancelTimer,
    pullEvent = M.pump(env.pullEvent, state) }
  for _, k in ipairs({ "time", "clock" }) do
    if deps.boardEnv and deps.boardEnv[k] then boardEnv[k] = deps.boardEnv[k] end
  end
  local board = boardLib.new({ title = "Crop farm", term = env.term, peripheral = env.peripheral, env = boardEnv, sound = false,
    presence = presence })

  local quit = false
  local function farm()
    -- Intents queued before a retry belong to the screen that is gone.
    pending = {}
    local ctx, f
    local shown = {}
    for i, l in ipairs(lines) do shown[i] = l end
    while true do
      ctx, f = load(env, shown)
      if ctx then break end
      if not hold(env, board, f) then
        quit = true
        return
      end
      shown = {}
      for i, l in ipairs(lines) do shown[i] = l end
    end
    local view = screen.new(board, shown, queueAction, presence)
    local w = env.widgets or widgetsLib.new(env.term, { pullEvent = env.pullEvent })
    local hooks = {
      show = function(v) view:show(v) end,
      startTimer = env.startTimer, cancelTimer = env.cancelTimer, pullEvent = env.pullEvent,
      takeAction = takeAction,
      qualification = env.weakQualification,
      -- The widget owns the terminal and the keys while it asks; the board sees nothing meanwhile.
      recoverPose = function(v)
        state.suspended = true
        local ok, pose, reanchor = pcall(setup.recover, w, v, ctx.config.dock)
        state.suspended = false
        board:mark(false)
        board:wake()
        if not ok then error(pose, 0) end
        return pose, reanchor
      end,
    }
    local s, why = service.new(ctx, hooks)
    if not s then app.fail("Crop farm cannot start", tostring(why)) end
    state.service = s
    -- Seed the first view before any event is forwarded: the first turtle operation can yield, and a presence that
    -- starts then must announce what the farm is about to do, never an empty snapshot.
    local seed = s:view()
    if seed.paused then
      seed = s:view({ kind = "off", code = "paused" })
    else
      seed.phase, seed.code = "busy", "dock" -- the farm's first work is the dock check
    end
    view:show(seed)
    local waitForAny = (env.parallel or parallel).waitForAny
    local ok, err = pcall(waitForAny, function() board:loop() end, function() s:run() end)
    -- The farm's timer is torn down before anything retries.
    state.service = nil
    s:close()
    if not ok then error(err, 0) end
  end

  -- The packet's readings follow the screen: when the farm ends in an error the crash screen clears the farm's fields, so
  -- the readings the screen last set (its values override) are cleared in the same single protected update that
  -- already says error / crashed (app.run adds the heading text next), so no packet of its own with an ok state and
  -- empty readings is ever sent and a prompt Quit still announces the crash. A Retry starts from an empty override
  -- (app.run resets the presence).
  local function body()
    local ok, err = pcall(farm)
    if not ok then
      -- Ctrl+T (the error value app.run takes for a stop) is not a crash: nothing is announced but the normal bye.
      if presence and err ~= "Terminated" then pcall(presence.set, presence, { state = "error", code = "crashed", values = false }) end
      error(err, 0)
    end
  end

  local result = app.run(M.PROGRAM, body, { board = board, startupMark = M.STARTUP_MARK, autoRetry = deps.autoRetry,
    env = { print = env.say } })
  return result and not quit
end

return M
