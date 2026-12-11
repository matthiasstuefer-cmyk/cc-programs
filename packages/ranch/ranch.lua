-- program: ranch
-- target: turtle
-- usage: ranch [install [force] | update]
-- requires: a turtle at its marked dock beside the pens, fuel, and Empty Buckets or Shears; a modem, an automata core and a colour screen are optional
-- Livestock ranch turtle: one module, one species, milk, wool or eggs collected automatically (no feeding or breeding in
-- this release: no qualified layout). "install" writes a startup.lua that starts it after a reboot. The work lives in ranch/main.lua, the dialogs in
-- ranch/setup.lua, every line of screen text in ranch/screen.lua, the worker in ranch/service.lua.
local installer = require("ranch.installer")

local PROGRAM = "ranch"
local command, modifier = ...
local argc = select("#", ...)

-- Updating repairs missing libraries too, so it runs before any library guard.
if command == "update" and argc == 1 then
  installer.call(PROGRAM)
  return
end

local installing = command == "install" and (argc == 1 or (argc == 2 and modifier == "force"))
if argc ~= 0 and not installing then
  print("Usage: ranch [install [force] | update]")
  return
end

for _, module in ipairs({ { "turtle_lib.pose", "turtle_lib" }, { "ui_lib.app", "ui_lib" } }) do
  if not pcall(require, module[1]) then
    print(module[2] .. " is missing: run `install " .. PROGRAM .. "` once more")
    return
  end
end

local main = require("ranch.main")
if installing then
  main.install(modifier == "force")
  return
end
if not turtle then
  print("ranch runs on a turtle.")
  return
end
main.run()
