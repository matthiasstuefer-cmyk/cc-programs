-- program: storage_crafter
-- target: turtle
-- usage: storage_crafter [install [force] | update]
-- requires: crafting turtle on the same wired modem network as the storage terminal computer
--
-- Lets the storage terminal computer use this turtle as a crafter. The turtle answers hello,
-- inspect and craft requests over rednet. Only computers on the wired network may send
-- requests; to restrict it to certain computers, list their ids in /.storage_crafter.dat:
--   { allow = { 3, 4 } }

local protocol = require("storage_crafter.crafter_protocol")
local crafter = require("storage_crafter.crafter_turtle")

local CONFIG_PATH = "/.storage_crafter.dat"

local args = { ... }
-- Updates (see the installer): "storage_crafter update" reinstalls the package from GitHub; every start
-- checks once whether a newer version is published (one line if so, nothing when offline).
-- Without /install.lua (a package copied in by hand) the check says nothing; update says how to get it.
local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/matthiasstuefer-cmyk/cc-programs/main/install.lua")
  end
end

-- "storage_crafter install" writes a startup.lua that runs storage_crafter after every reboot. A startup.lua this
-- program did not write (its first line is not the mark) is kept unless "install force" is given.
local STARTUP_FILE = "startup.lua"
local STARTUP_MARK = "-- storage_crafter startup"

local function installStartup(force)
  if fs.exists(STARTUP_FILE) then
    local handle = fs.open(STARTUP_FILE, "r")
    local text = handle and handle.readAll() or ""
    if handle then handle.close() end
    if text:sub(1, #STARTUP_MARK + 1) ~= STARTUP_MARK .. "\n" and not force then
      print("startup.lua already exists and was not written by storage_crafter.")
      print("Keep it, or replace it with: storage_crafter install force")
      return
    end
  end
  local handle = fs.open(STARTUP_FILE, "w")
  if not handle then
    print("Cannot write startup.lua")
    return
  end
  handle.write(STARTUP_MARK .. "\nshell.run(\"storage_crafter\")\n")
  handle.close()
  print("Installed startup.lua: storage_crafter starts after every reboot.")
end

if args[1] == "update" then
  installer("storage_crafter")
  return
end

if type(turtle) ~= "table" or type(turtle.craft) ~= "function" then
  print("This program needs a crafting turtle.")
  return
end
if args[1] == "install" then
  installStartup(args[2] == "force")
  return
elseif args[1] ~= nil then
  print("Usage: storage_crafter [install [force] | update]")
  return
end
installer("check", "storage_crafter")

local modem = peripheral.find("modem", function(_, m) return not m.isWireless() end)
if not modem then
  print("No wired modem found.")
  return
end

rednet.open(peripheral.getName(modem))
local label = os.getComputerLabel() or ("crafter_" .. os.getComputerID())
crafter.host(rednet, protocol.PROTOCOL, label, os.getComputerID(), print)

local config = crafter.loadConfig(CONFIG_PATH, print)
local allowed = crafter.allowedSenders(peripheral, config)
local cache = protocol.newReplyCache(protocol.CACHE_SIZE)
print("Crafter ready as " .. label)

local dropped = {}

local function serve()
  while true do
    local sender, msg = rednet.receive(protocol.PROTOCOL)
    if sender and allowed[sender] then
      local reply = crafter.handle(turtle, msg, cache)
      if reply then rednet.send(sender, reply, protocol.PROTOCOL) end
    elseif sender then
      crafter.noteDropped(dropped, sender, print)
    end
  end
end

local function refresh()
  while true do
    local event = os.pullEvent()
    if event == "peripheral" or event == "peripheral_detach" then
      allowed = crafter.allowedSenders(peripheral, config)
    end
  end
end

parallel.waitForAny(serve, refresh)
