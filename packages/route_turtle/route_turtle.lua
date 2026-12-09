-- program: route_turtle
-- target: turtle
-- usage: route_turtle [install [force] | update]
-- requires: wireless or ender modem, fuel
-- Route turtle service: runs taught jobs and recording commands for paired pockets and
-- computers over route.v1. "install" writes a startup.lua that starts it after a reboot.
-- Message handling lives in src/lib/route_service.lua, recording in route_recorder.lua.
local config = require("src.lib.config")
local route_job = require("src.lib.route_job")
local route_library = require("src.lib.route_library")
local route_log = require("src.lib.route_log")
local route_map = require("src.lib.route_map")
local route_path = require("src.lib.route_path")
local route_pose = require("src.lib.route_pose")
local route_proto = require("src.lib.route_proto")
local route_service = require("src.lib.route_service")
local route_travel = require("src.lib.route_travel")
local route_util = require("src.lib.route_util")

local CONFIG_FILE = "config/route_turtle.dat"
local POSE_FILE = "state/route/pose.dat"
local STARTUP_FILE = "startup.lua"
local STARTUP_MARK = "-- route_turtle startup"
local GPS_TIMEOUT = 2

local args = { ... }

-- Updates (see the installer): "route_turtle update" reinstalls the package from GitHub; every start
-- checks once whether a newer version is published (one line if so, nothing when offline).
-- Without /install.lua (a package copied in by hand) the check says nothing; update says how to get it.
local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/matthiasstuefer-cmyk/cc-programs/main/install.lua")
  end
end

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
  d.label = os.getComputerLabel() or ("route-" .. os.getComputerID())
  return d
end

local function install(force)
  if fs.exists(STARTUP_FILE) then
    local handle = fs.open(STARTUP_FILE, "r")
    local text = handle and handle.readAll() or ""
    if handle then
      handle.close()
    end
    -- Ours when its first line is the mark (this program's text also contains the mark).
    if text:sub(1, #STARTUP_MARK + 1) ~= STARTUP_MARK .. "\n" and not force then
      print("startup.lua already exists and was not written by route_turtle.")
      print("Keep it, or replace it with: route_turtle install force")
      return
    end
  end
  local handle = fs.open(STARTUP_FILE, "w")
  if not handle then
    print("Cannot write startup.lua")
    return
  end
  handle.write(STARTUP_MARK .. "\nshell.run(\"route_turtle\")\n")
  handle.close()
  print("Installed startup.lua: route_turtle starts after every reboot.")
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

-- Turtle screen -----------------------------------------------------------------------

local function poseLine(v)
  if v.poseState == "known" and v.pose then
    return string.format("Pose: %d,%d,%d %s", v.pose.x, v.pose.y, v.pose.z, v.compass or ("f" .. v.pose.f))
  elseif v.poseState == "pending" then
    return "Pose: checking..."
  elseif not v.dock then
    return "Pose: no dock set up"
  end
  return "Pose: unknown, drive to dock"
end

local function jobLine(v)
  if v.job then
    return string.format("Job: %s %s %s", tostring(v.job.name), v.job.step and ("#" .. v.job.step) or "", v.job.text or "")
  elseif v.saved then
    return "Stopped: " .. tostring(v.saved.name) .. (v.pendingResume and " (waits for pose)" or " (resume/abort)")
  elseif v.recording then
    return "Recording"
  end
  return "Job: idle"
end

local function lastLine(v)
  local r = v.last
  if not r then
    return "Last: none"
  end
  return "Last: " .. r.type .. " " .. tostring(r.job or r.jobId) .. (r.reason and (": " .. r.reason) or "")
end

local function draw(svc)
  local v = svc:view()
  local lines = { "route_turtle " .. tostring(v.label) }
  if v.code then
    lines[#lines + 1] = "Pairing code: " .. v.code
  elseif v.paired == 0 then
    lines[#lines + 1] = "Not paired. P: pairing code"
  else
    lines[#lines + 1] = "Paired: " .. v.paired .. " (P: pair more)"
  end
  lines[#lines + 1] = poseLine(v)
  if v.question then
    lines[#lines + 1] = "Which way does it face? Arrows"
    lines[#lines + 1] = "or N E S W (or answer on the pocket)"
  end
  lines[#lines + 1] = jobLine(v)
  lines[#lines + 1] = lastLine(v)
  lines[#lines + 1] = "Fuel: " .. tostring(v.fuel) .. "  Map: " .. v.mapCells .. (v.mapFull and " FULL" or "")
  local w, h = term.getSize()
  term.clear()
  for i, line in ipairs(lines) do
    if i > h then
      break
    end
    term.setCursorPos(1, i)
    term.write(line:sub(1, w))
  end
end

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

-- Facing answers on the turtle screen: arrow keys (up = north) and the letters N E S W.
local ARROW_COMPASS = { [keys.up] = "north", [keys.right] = "east", [keys.down] = "south", [keys.left] = "west" }
local CHAR_COMPASS = { n = "north", e = "east", s = "south", w = "west" }

-- The turtle screen: dock setup when there is none, then status, redrawn on change.
-- P shows a pairing code; while a code is shown one timer clears it when it expires.
-- While recovery asks which way the turtle faces, the arrow keys or N E S W answer.
local function screen(svc, ep)
  if not svc.pose:dock() then
    setupScreen(svc)
  end
  local codeTimer
  local function newCode()
    ep:startPairing()
    codeTimer = os.startTimer(route_proto.CODE_TTL_MS / 1000 + 1)
  end
  if #ep:pairedIds() == 0 then
    newCode()
  end
  draw(svc)
  while true do
    local ev, p1 = os.pullEvent()
    local facing = svc.question and ((ev == "key" and ARROW_COMPASS[p1]) or (ev == "char" and CHAR_COMPASS[p1:lower()]))
    if facing then
      svc:answer(facing)
    elseif ev == "key" and p1 == keys.p then
      newCode()
      draw(svc)
    elseif ev == route_service.REDRAW_EVENT or (ev == "timer" and p1 == codeTimer) then
      draw(svc)
    end
  end
end

-- Main --------------------------------------------------------------------------------

local function main()
  if args[1] == "update" then
    installer("route_turtle")
    return
  end
  if type(turtle) ~= "table" then
    print("route_turtle runs on a turtle: no turtle API found.")
    return
  end
  if args[1] == "install" then
    install(args[2] == "force")
    return
  elseif args[1] ~= nil then
    print("Usage: route_turtle [install [force] | update]")
    return
  end
  installer("check", "route_turtle")
  local modem = findModem()
  if not modem then
    print("route_turtle needs a wireless or ender modem attached.")
    return
  end
  rednet.open(peripheral.getName(modem))

  local base = defaults()
  config.ensure(CONFIG_FILE, base)
  local cfg = config.load(CONFIG_FILE, base)
  -- route_map clamps mapCap to its storage budget (MAX_CAP), also for older configs.
  local map, mapErr = route_map.load(route_service.MAP_FILE, { cap = cfg.mapCap, blockedTtl = cfg.blockedTtl })
  if not map then
    print("Cannot load the map: " .. tostring(mapErr))
    return
  end
  local lib, libErr = route_library.loadLibrary(route_library.DEFAULT_DIR)
  if not lib then
    print("Cannot load the library: " .. tostring(libErr))
    return
  end
  local svc
  local pose, poseErr = route_pose.open(POSE_FILE, { turtle = turtle, map = map, gps = gpsLocate(),
    ask = function(question)
      return svc:ask(question)
    end })
  if not pose then
    print("Cannot load the pose: " .. tostring(poseErr))
    return
  end
  local ep = route_proto.endpoint({ rednet = rednet, selfId = os.getComputerID(), label = cfg.label, isTurtle = true })
  ep:host()
  svc = route_service.new({
    ep = ep, pose = pose, map = map, lib = lib, cfg = cfg, turtle = turtle, peripheral = peripheral,
    redstone = redstone, label = cfg.label, log = route_log.open(route_log.PATH, { max = cfg.transferLogMax }),
  })

  -- The worker goes first, so boot recovery runs before the first message is answered.
  local ok, err = pcall(parallel.waitForAny, function()
    svc:work()
  end, function()
    svc:serve()
  end, function()
    screen(svc, ep)
  end)
  svc:shutdown()
  if not ok then
    error(err, 0)
  end
end

local ok, err = pcall(main)
if not ok then
  if err == "Terminated" then
    print("route_turtle stopped.")
  else
    print("Error: " .. tostring(err))
  end
end
