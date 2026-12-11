-- program: dashboard
-- target: computer | pocket
-- usage: dashboard [install [force] | update]
-- requires: a modem; monitors on a side of the computer are optional

local PROGRAM = "dashboard"
local STARTUP_MARK = "-- dashboard startup"

local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

local command, modifier = ...
local argc = select("#", ...)
if command == "update" and argc == 1 then
  installer(PROGRAM)
  return
end

local installing = command == "install" and (argc == 1 or (argc == 2 and modifier == "force"))
if argc ~= 0 and not installing then
  print("Usage: dashboard [install [force] | update]")
  return
end
if installing and pocket then
  print("Startup install is unavailable on a pocket computer.")
  return
end

local hasUi, app = pcall(require, "ui_lib.app")
if not hasUi then
  print("ui_lib is missing: run `install dashboard` once more")
  return
end
local hasNet, presenceLib = pcall(require, "net_lib.presence")
if not hasNet or not pcall(require, "net_lib.watch") then
  print("net_lib is missing: run `install dashboard` once more")
  return
end

if installing then
  app.installStartup(STARTUP_MARK, PROGRAM, modifier == "force")
  return
end

local model = require("dashboard.model")
local screen = require("dashboard.screen")
local updateLines = app.updateLines(installer, PROGRAM)
local presence = presenceLib.new({ program = PROGRAM })
local board = require("ui_lib.board").new({
  title = "Dashboard", presence = presence, monitorMinWidth = model.WIDE,
})

app.run(PROGRAM, function()
  local view = screen.new({ board = board, presence = presence, updateLines = updateLines })
  view:run()
end, { board = board, startupMark = STARTUP_MARK })
