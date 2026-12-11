-- program: tree_farm
-- target: turtle
-- usage: tree_farm [status | reset | unpair | install [force] | update]
-- requires: delivery chest below the turtle, a sapling, fuel (its own logs)
-- Tree farm turtle: waits beside one sapling, chops the grown tree, replants and delivers. "install" writes a
-- startup.lua that starts it after a reboot. The work lives in tree_farm/main.lua, every line of text in
-- tree_farm/status.lua.
local args = { ... }
local command = args[1]

-- Updating repairs missing dependencies too.
if command == "update" then
  if fs.exists("/install.lua") then
    shell.run("/install.lua", "tree_farm")
  else
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
  return
end
if not pcall(require, "turtle_lib.pose") then
  print("turtle_lib is missing: run `install tree_farm` once more")
  return
end
if not pcall(require, "ui_lib.style") then
  print("ui_lib is missing: run `install tree_farm` once more")
  return
end
-- net_lib is optional: an old install without it runs without announcing (one line says so, below).
local hasPresence, presenceLib = pcall(require, "net_lib.presence")
local main = require("tree_farm.main")
local status = require("tree_farm.status")

if command == "install" then
  main.install(args[2] == "force")
elseif command == "status" then
  main.status()
elseif command == "reset" then
  main.reset()
elseif command == "unpair" then
  main.unpair()
elseif command ~= nil then
  print(status.MESSAGES.usage)
else
  -- Every start checks once whether a newer version is published (one line if so, nothing when offline).
  if fs.exists("/install.lua") then
    shell.run("/install.lua", "check", "tree_farm")
  end
  local presence
  if hasPresence then
    local made, p = pcall(presenceLib.new, { program = "tree_farm" })
    presence = made and p or nil
    -- main.run starts it once the config, state and pose are valid: a farm that cannot start never appears on rednet.
  else
    print(status.MESSAGES.no_net_lib)
  end
  local ok, err = pcall(main.run, args, { presence = presence })
  if not ok then
    if err == "Terminated" then
      if presence then
        pcall(presence.stop, presence)
      end
      print(status.MESSAGES.stopped)
    else
      if presence then
        local readable, description = pcall(tostring, err)
        local firstLine = (readable and description or type(err)):match("^[^\r\n]*")
        local published = pcall(presence.set, presence, { state = "error", code = "crashed", text = firstLine })
        if published then pcall(presence.flush, presence) end
      end
      error(err, 0)
    end
  end
end
