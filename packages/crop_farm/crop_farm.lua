-- program: crop_farm
-- target: turtle
-- usage: crop_farm [setup | reconfigure | install [force] | update]
-- requires: a dock with a delivery chest below and a marker block on its left, fuel, a crop field
-- Crop farm turtle: walks one overhead route over a field, cuts the ripe crops, replants and delivers.
-- "setup" asks for the crop, size and dock and checks the dock marker; "reconfigure" changes the crop or
-- size at a finished pass; "install" writes a startup.lua that starts it after a reboot. The work lives in
-- crop_farm/main.lua (the saved farm in service.lua), every screen in screen.lua and setup.lua.
local PROGRAM = "crop_farm"
local STARTUP_MARK = "-- crop_farm startup"
local USAGE = "Usage: crop_farm [setup | reconfigure | install [force] | update]"

local installer = require("crop_farm.installer")

local command, modifier = ...
local argc = select("#", ...)

-- Updating repairs missing libraries too: it runs before any library is needed.
if command == "update" and argc == 1 then
  installer.call(PROGRAM)
  return
end

local installing = command == "install" and (argc == 1 or (argc == 2 and modifier == "force"))
local setting = (command == "setup" or command == "reconfigure") and argc == 1
if argc ~= 0 and not installing and not setting then
  print(USAGE)
  return
end

local missing = installer.guard(PROGRAM, { "turtle_lib.pose", "ui_lib.style" }, require)
if missing then
  print(missing)
  return
end

local app = require("ui_lib.app")

if installing then
  app.installStartup(STARTUP_MARK, PROGRAM, modifier == "force")
  return
end

if setting then
  -- The dialogs draw on the terminal; a crash lands on app.run's error screen (its board is made only then).
  app.run(PROGRAM, function()
    -- The same evidence-bound profiles as the running farm: the route fingerprint includes the evidence.
    require("crop_farm.setup").run(command, require("crop_farm.main").withEvidence())
  end)
  return
end

require("crop_farm.main").run()
