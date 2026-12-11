-- program: storage_crafter
-- target: turtle
-- usage: storage_crafter [install [force] | update]
-- requires: crafting turtle on the same wired modem network as the storage terminal computer
--
-- Lets the storage terminal computer use this turtle as a crafter. The turtle answers hello,
-- inspect and craft requests over rednet. Only computers on the wired network may send
-- requests; to restrict it to certain computers, list their ids in /.storage_crafter.dat:
--   { allow = { 3, 4 } }
-- The turtle shows a status board (ui_lib.board, also on side monitors); a crash ends on the ui_lib error screen.

-- Updates (see the installer): "storage_crafter update" reinstalls the package from GitHub; every start
-- checks once whether a newer version is published (one line if so, nothing when offline).
-- Without /install.lua (a package copied in by hand) the check says nothing; update says how to get it.
-- This helper has a second copy in route_turtle/src/lib/installer_call.lua (a package cannot share a file
-- with another, and update must run before any library): change both together.
local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

-- "update" runs before the ui_lib guard: it is how an old install gets its libraries.
if (...) == "update" then
  installer("storage_crafter")
  return
end

if not pcall(require, "ui_lib.style") then
  print("ui_lib is missing: run `install storage_crafter` once more")
  return
end

-- net_lib is optional: an old install without it runs without announcing (the line is shown as a board note).
local hasPresence, presenceLib = pcall(require, "net_lib.presence")
local app = require("ui_lib.app")
local board = require("ui_lib.board")
local protocol = require("storage_crafter.crafter_protocol")
local crafter = require("storage_crafter.crafter_turtle")
local crafter_screen = require("storage_crafter.crafter_screen")
local crafter_commands = require("storage_crafter.crafter_commands")

local CONFIG_PATH = crafter.CONFIG_PATH

local args = { ... }
-- Updates: see the top of this file (update runs before the ui_lib guard).

-- "storage_crafter install" writes a startup.lua that runs storage_crafter after every reboot
-- (app.installStartup): a startup.lua this program did not write is kept unless "install force" is given.
local STARTUP_MARK = crafter_commands.STARTUP_MARK -- the restart command checks the same line

-- The board of this run, shared by the status screen and the error screen (app.run resets it on every
-- retry). Made only on the service path, so install, update and usage never scan or draw on monitors.
local screenBoard
local presence
local NO_NET_LIB = "net_lib is missing: run `install storage_crafter` once more"
local label = os.getComputerLabel() or ("crafter_" .. os.getComputerID())

local function main()
  if type(turtle) ~= "table" or type(turtle.craft) ~= "function" then
    print("This program needs a crafting turtle.")
    return
  end
  if args[1] == "install" then
    app.installStartup(STARTUP_MARK, "storage_crafter", args[2] == "force")
    return
  elseif args[1] ~= nil then
    print("Usage: storage_crafter [install [force] | update]")
    return
  end
  -- The installer's check prints its "Update available" lines; the board's first redraw would wipe them, so
  -- they are captured (whole, on a wide invisible window) and shown as board notes.
  local updateLines = app.updateLines(installer, "storage_crafter")

  local modem = peripheral.find("modem", function(_, m) return not m.isWireless() end)
  if not modem then
    app.fail("No wired modem found", "The crafter talks to vault over a wired modem.",
      "Attach a wired modem and connect it to the storage network.")
  end

  local b = screenBoard
  local screen = crafter_screen.new(b, { presence = presence })
  for _, line in ipairs(updateLines) do screen:note(line) end
  if not hasPresence then screen:note(NO_NET_LIB) end
  rednet.open(peripheral.getName(modem))
  crafter.host(rednet, protocol.PROTOCOL, label, os.getComputerID(), function(line) screen:note(line) end)

  local config = crafter.loadConfig(CONFIG_PATH, function(line) screen:note(line) end)
  local allowed = crafter.allowedSenders(peripheral, config)
  local cache = protocol.newReplyCache(protocol.CACHE_SIZE)
  local dropped = {}

  -- net_lib commands (pairing and restart); without net_lib the turtle runs without them. A restart waits
  -- until no request is being served (`serving`) and then reboots from check().
  local commands
  local serving = false
  if hasPresence then
    local made, why = crafter_commands.new({
      presence = presence,
      busy = function() return serving end,
      reboot = function() os.reboot() end,
      startupHas = function() return app.startupHas(STARTUP_MARK) end,
      onChange = function() screen:pairChanged() end,
    })
    commands = made
    if made then screen:setPairing(made.cmd) else screen:note(tostring(why)) end
  end

  local function serve()
    while true do
      local sender, msg = rednet.receive(protocol.PROTOCOL)
      if sender and allowed[sender] then
        -- A repeated request id is answered from the cache without crafting: not a new job on the screen.
        local repeated = protocol.isRequest(msg) and cache.get(msg.id) ~= nil
        if not repeated then screen:request(sender, msg) end
        serving = true
        local handled, reply = pcall(crafter.handle, turtle, msg, cache)
        serving = false
        if not handled then error(reply, 0) end
        if reply then rednet.send(sender, reply, protocol.PROTOCOL) end
        if not repeated then screen:reply(sender, msg, reply) end
        if commands then commands:check() end
      elseif sender then
        crafter.noteDropped(dropped, sender, function(line) screen:dropped(sender, line) end)
      end
    end
  end

  -- Event-driven: wakes only when a peripheral comes or goes, never on a timer.
  local function refresh()
    while true do
      local event = os.pullEvent()
      if event == "peripheral" or event == "peripheral_detach" then
        allowed = crafter.allowedSenders(peripheral, config)
      end
    end
  end

  b:onKey("q", function() error("Terminated", 0) end, "Q quit")
  screen:ready(label)
  b:redraw()
  local workers = { serve, refresh, function() b:loop() end }
  if commands then
    workers[#workers + 1] = function() commands:run() end
  end
  local ok, err = pcall(parallel.waitForAny, unpack(workers))
  if commands then commands:stop() end
  if not ok then error(err, 0) end
end

if args[1] == nil and type(turtle) == "table" and type(turtle.craft) == "function" then
  if hasPresence then presence = presenceLib.new({ program = "storage_crafter" }) end
  screenBoard = board.new({ title = "Crafter " .. label, presence = presence })
end
app.run("storage_crafter", main, { startupMark = STARTUP_MARK, board = screenBoard })
