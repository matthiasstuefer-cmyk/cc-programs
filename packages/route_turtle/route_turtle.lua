-- program: route_turtle
-- target: turtle
-- usage: route_turtle [install [force] | update]
-- requires: wireless or ender modem, fuel
-- Route turtle service: runs taught jobs and recording commands for paired pockets and
-- computers over route.v1. "install" writes a startup.lua that starts it after a reboot.
-- Message handling lives in src/lib/route_service.lua, recording in route_recorder.lua, the status board
-- (ui_lib.board, also on side monitors) in route_screen.lua. A crash ends on the ui_lib error screen.
-- Guard: an installer from before dependencies installs this package without turtle_lib once.
-- Say so in one line and stop; a second "install route_turtle" fetches it. Must stay the first library require.
-- "update" runs before the guards: it is how an old install gets its libraries.
local installerCall = require("src.lib.installer_call")
local installer = installerCall.run
if (...) == "update" then
  installer("route_turtle")
  return
end
-- Libraries are checked in order; the first missing one is named.
local missing = installerCall.guard("route_turtle", { "turtle_lib.pose", "ui_lib.style" }, require)
if missing then
  print(missing)
  return
end
-- net_lib is optional: an old install without it runs without announcing (one line says so, below).
local hasPresence, presenceLib = pcall(require, "net_lib.presence")
local app = require("ui_lib.app")
local pair_prompt = require("ui_lib.pair_prompt")
local board = require("ui_lib.board")
local config = require("src.lib.config")
local route_commands = require("src.lib.route_commands")
local route_job = require("src.lib.route_job")
local route_library = require("src.lib.route_library")
local route_log = require("src.lib.route_log")
local route_map = require("src.lib.route_map")
local route_path = require("src.lib.route_path")
local route_pose = require("src.lib.route_pose")
local route_proto = require("src.lib.route_proto")
local route_screen = require("src.lib.route_screen")
local route_service = require("src.lib.route_service")
local route_travel = require("src.lib.route_travel")
local route_util = require("src.lib.route_util")

local CONFIG_FILE = "config/route_turtle.dat"
local POSE_FILE = "state/route/pose.dat"
local STARTUP_MARK = "-- route_turtle startup"
local GPS_TIMEOUT = 2
local NO_NET_LIB = "net_lib is missing: run `install route_turtle` once more"

local args = { ... }

-- Updates: see src/lib/installer_call.lua (dispatched above, before the library guards).

local SETUP_ERRORS = {
  no_landmark = "there is no block there to use as the landmark",
  bad_compass = "unknown compass direction",
  bad_landmark_dir = "the landmark must be down or front",
  bad_world = "the coordinates must be three whole numbers",
  save_failed = "could not save the pose file",
}

-- Every setting the route modules read, with their own defaults, plus the program's.
local function defaults()
  local d = {}
  for _, t in ipairs({ route_travel.DEFAULTS, route_library.DEFAULTS, route_job.DEFAULTS }) do
    for k, v in pairs(t) do
      d[k] = route_util.copy(v)
    end
  end
  d.nodeLimit = route_path.DEFAULTS.nodeLimit
  d.mapCap = route_map.DEFAULT_CAP
  d.blockedTtl = route_map.DEFAULT_BLOCKED_TTL
  d.transferLogMax = route_log.DEFAULT_MAX
  d.mapSaveEvery = route_service.MAP_SAVE_EVERY
  d.mapSaveCells = route_service.MAP_SAVE_CELLS
  d.mapSaveSecs = route_service.MAP_SAVE_SECS
  d.askTimeout = route_service.ASK_TIMEOUT
  d.fuelTarget = route_service.FUEL_TARGET -- the net_lib "Refuel" command burns inventory fuel up to this (0..100000)
  d.label = os.getComputerLabel() or ("route-" .. os.getComputerID())
  return d
end

local function findModem()
  return peripheral.find("modem", function(_, modem)
    return type(modem.isWireless) == "function" and modem.isWireless()
  end)
end

local function gpsLocate()
  if type(gps) == "table" and type(gps.locate) == "function" then
    return gps.locate
  end
  return nil
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Turtle screen ---------------------------------------------------------------------

-- Asks until check(answer) returns a value (false counts); check returns nil, hint otherwise.
local function prompt(question, check, default)
  while true do
    print(question)
    write("> ")
    local value, hint = check(trim(read(nil, nil, nil, default)))
    if value ~= nil then
      return value
    end
    print(hint)
  end
end

local function setupScreen(svc)
  local done = false
  repeat
    term.clear()
    term.setCursorPos(1, 1)
    print("Dock setup: park the turtle on its dock, facing the way it leaves.")
    local compass = prompt("Compass direction it faces (F3)?", function(a)
      a = a:lower()
      for _, c in ipairs(route_pose.COMPASS) do
        if c == a then
          return c
        end
      end
      return nil, "Type north, east, south or west."
    end)
    local dir = prompt("Landmark block: down or front?", function(a)
      a = a:lower()
      if a == "down" or a == "front" then
        return a
      end
      return nil, "Type down or front."
    end)
    local default
    local locate = gpsLocate()
    if locate then
      local x, y, z = locate(GPS_TIMEOUT)
      if type(x) == "number" and type(y) == "number" and type(z) == "number" then
        default = string.format("%d %d %d", math.floor(x + 0.5), math.floor(y + 0.5), math.floor(z + 0.5))
      end
    end
    local world = prompt("Dock F3 x y z (blank: skip)?", function(a)
      if a == "" then
        return false
      end
      local x, y, z = a:match("^(-?%d+)[%s,]+(-?%d+)[%s,]+(-?%d+)$")
      if x then
        return { x = tonumber(x), y = tonumber(y), z = tonumber(z) }
      end
      return nil, "Type three whole numbers, or leave it blank."
    end, default)
    local err
    done, err = svc:setupDock(compass, dir, world or nil)
    if not done then
      print("Setup failed: " .. (SETUP_ERRORS[err] or tostring(err)))
      print("Press any key to try again.")
      os.pullEvent("key")
    end
  until done
end

-- The turtle screen: dock setup when there is none (plain prompts), then the ui_lib status board on the
-- terminal and any side monitor. route_screen maps the service state to the board; it is refreshed only on
-- the service's redraw event, when the pairing code expires and when a net_lib pair request arrives or ends
-- (Allow / Deny buttons; "Unpair all" clears the net_lib list only). P shows a pairing code (the code timer
-- exists only while one is shown). While recovery asks which way the turtle faces, the arrow keys or
-- N E S W answer (route_screen.bindKeys).
local function screen(b, svc, ep, cfg, updateLines, presence, cmd)
  if not svc.pose:dock() then
    setupScreen(svc)
  end
  b:set({ title = "route_turtle " .. tostring(cfg.label) })
  local refresh
  local codeTimer
  -- A pairing code and the timer that ends it: one place for both.
  local function startCode()
    ep:startPairing()
    codeTimer = os.startTimer(route_proto.CODE_TTL_MS / 1000 + 1)
  end
  local unpairNote -- what "Unpair all" did, shown until the next pair request or new code
  local function newCode()
    unpairNote = nil
    startCode()
    refresh()
  end
  route_screen.bindKeys(b, svc, newCode)
  if #ep:pairedIds() == 0 then
    startCode()
  end
  local function notes()
    if not unpairNote then
      return updateLines
    end
    local out = {}
    for i, line in ipairs(updateLines) do
      out[i] = line
    end
    out[#out + 1] = unpairNote
    return out
  end
  -- The net_lib side of the board: pair request notice and Allow / Deny, and the armed "Unpair all".
  local function dynamic()
    local out = { notes = notes() }
    if not cmd then
      return out
    end
    local pending = cmd:pending()
    local buttons = pair_prompt.boardButtons(cmd) or {}
    if pending then
      out.pair, out.pairText = true, pair_prompt.heading(pending)
    end
    if #cmd.trust:list() > 0 then
      buttons[#buttons + 1] = { label = "Unpair all", role = "bad", confirm = true, fn = function()
        local n = #cmd.trust:list()
        local ok, why = cmd:unpairAll()
        if not ok then
          unpairNote = "Could not unpair: " .. tostring(why) .. ". " .. n .. " computer(s) still command this turtle."
        else
          unpairNote = "Unpaired " .. n .. " computer(s). " .. #ep:pairedIds()
            .. " route remote(s) still command this turtle; unpair those on the route remote."
        end
        refresh()
      end }
    end
    out.buttons = #buttons > 0 and buttons or false
    return out
  end
  refresh = route_screen.bind(b, svc, { fuelMargin = cfg.fuelMargin, presence = presence, dynamic = dynamic })
  local function watch()
    while true do
      local ev, p1 = os.pullEvent()
      if ev == "net_lib_pair" then
        unpairNote = nil
        refresh()
      elseif route_screen.refreshOn(ev) or (ev == "timer" and p1 == codeTimer) then
        refresh()
      end
    end
  end
  local function run()
    b:loop()
  end
  parallel.waitForAny(run, watch)
end

-- The one board of this run, shared by the status screen and the error screen (app.run resets it on every
-- retry). Made only on the service path, so install, update and usage never scan or draw on monitors;
-- board.new scans the side monitors once and draws nothing until its loop runs.
local screenBoard
local presence

-- Main --------------------------------------------------------------------------------

local function main()
  if type(turtle) ~= "table" then
    print("route_turtle runs on a turtle: no turtle API found.")
    return
  end
  if args[1] == "install" then
    app.installStartup(STARTUP_MARK, "route_turtle", args[2] == "force")
    return
  elseif args[1] ~= nil then
    print("Usage: route_turtle [install [force] | update]")
    return
  end
  -- The installer's check prints its "Update available" lines; the board's first redraw would wipe them, so
  -- they are captured (whole, on a wide invisible window) and shown as board notes.
  local updateLines = app.updateLines(installer, "route_turtle")
  if not hasPresence then updateLines[#updateLines + 1] = NO_NET_LIB end
  local modem = findModem()
  if not modem then
    app.fail("No wireless modem", "route_turtle needs a wireless or ender modem attached.",
      "Attach one to the turtle, then press R.")
  end
  rednet.open(peripheral.getName(modem))

  local base = defaults()
  config.ensure(CONFIG_FILE, base)
  local cfg = config.load(CONFIG_FILE, base)
  -- route_map clamps mapCap to its storage budget (MAX_CAP), also for older configs.
  local map, mapErr = route_map.load(route_service.MAP_FILE, { cap = cfg.mapCap, blockedTtl = cfg.blockedTtl })
  if not map then
    app.fail("Cannot load the map", tostring(mapErr),
      "Fix or delete " .. route_service.MAP_FILE .. ", then press R.")
  end
  local lib, libErr = route_library.loadLibrary(route_library.DEFAULT_DIR)
  if not lib then
    app.fail("Cannot load the library", tostring(libErr),
      "Fix or delete the files in " .. route_library.DEFAULT_DIR .. ", then press R.")
  end
  local svc
  local cmd -- the net_lib command object (route_commands), nil without net_lib
  local pose, poseErr = route_pose.open(POSE_FILE, { turtle = turtle, map = map, gps = gpsLocate(),
    ask = function(question)
      return svc:ask(question)
    end })
  if not pose then
    app.fail("Cannot load the pose", tostring(poseErr),
      "Fix or delete " .. POSE_FILE .. " (the turtle then asks for its dock again), then press R.")
  end
  local ep = route_proto.endpoint({ rednet = rednet, selfId = os.getComputerID(), label = cfg.label, isTurtle = true })
  ep:host()
  svc = route_service.new({
    ep = ep, pose = pose, map = map, lib = lib, cfg = cfg, turtle = turtle, peripheral = peripheral,
    redstone = redstone, label = cfg.label, log = route_log.open(route_log.PATH, { max = cfg.transferLogMax }),
    -- Restart command: a reboot brings the service back only through the startup file this program wrote.
    canRestart = function()
      return app.startupHas(STARTUP_MARK)
    end,
    restart = function()
      -- A waiting pair request hears "timeout", the bye goes out, then the reboot.
      if cmd then pcall(cmd.stop, cmd) end
      if presence then pcall(presence.stop, presence) end
      os.reboot()
    end,
  })
  -- net_lib commands (pairing and remote control); without net_lib the turtle runs without them.
  if hasPresence then
    local made, why = route_commands.new(svc, ep, { presence = presence })
    cmd = made
    if not made then updateLines[#updateLines + 1] = tostring(why) end
  end

  -- The worker goes first, so boot recovery runs before the first message is answered.
  local workers = {
    function()
      svc:work()
    end,
    function()
      svc:serve()
    end,
    function()
      screen(screenBoard, svc, ep, cfg, updateLines, presence, cmd)
    end,
  }
  if cmd then
    workers[#workers + 1] = function()
      cmd:run()
    end
  end
  local ok, err = pcall(parallel.waitForAny, table.unpack(workers))
  if cmd then
    cmd:stop()
  end
  svc:shutdown()
  if not ok then
    error(err, 0)
  end
end

if args[1] == nil and type(turtle) == "table" then
  if hasPresence then presence = presenceLib.new({ program = "route_turtle" }) end
  screenBoard = board.new({ title = "route_turtle", presence = presence })
end
app.run("route_turtle", main, { startupMark = STARTUP_MARK, board = screenBoard })
