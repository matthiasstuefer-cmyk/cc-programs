-- program: remote
-- target: computer | pocket
-- usage: remote [update]
-- requires: a modem; machines that announce net_lib commands
-- Remote control: lists the machines that announce commands, pairs with one by computer id (the player
-- allows it on that machine) and sends it pause, resume, restart, go home, refuel and the like. The
-- screens live in remote/main.lua; the paired ids are only a marker in /.remote.dat, the machine's own
-- trust file decides. A tool you open when you need it, not a service: there is no `install`.

local PROGRAM = "remote"

local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

local command = ...
local argc = select("#", ...)
if command == "update" and argc == 1 then
  installer(PROGRAM)
  return
end
if argc ~= 0 then
  print("Usage: remote [update]")
  return
end

local hasUi, app = pcall(require, "ui_lib.app")
if not hasUi or not pcall(require, "ui_lib.widgets") then
  print("ui_lib is missing: run `install remote` once more")
  return
end
local hasNet, presenceLib = pcall(require, "net_lib.presence")
if not hasNet or not pcall(require, "net_lib.watch") or not pcall(require, "net_lib.command") then
  print("net_lib is missing: run `install remote` once more")
  return
end

local updateLines = app.updateLines(installer, PROGRAM)
local main = require("remote.main")
local presence = presenceLib.new({ program = PROGRAM })

local ok, err = pcall(main.run, { presence = presence, updateLines = updateLines })
if not ok then
  if err == "Terminated" then
    print(PROGRAM .. " stopped.")
  else
    print(PROGRAM .. " stopped with an error: " .. tostring(err))
  end
end
