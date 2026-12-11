-- program: vault
-- target: computer
-- usage: vault [install [force] | update]
-- requires: storage_terminal peripheral and inventory peripherals (chests) on a wired modem network
--
-- The full storage program: everything the ROM storage_demo does, plus per-player pins, a config
-- file (/.storage_demo.dat: theme, promptSteps, statusScale, chests), folder tiles, the wireless
-- relay and the extension hooks other packages build on. Installed extensions load by themselves:
-- every package folder beside vault/ that holds a vault_extension.lua (storage_crafter/ adds
-- crafting). Install the content of the vault package onto a computer root.
-- The API is documented in: help storage_terminal

local args = { ... }
-- Updates (see the installer): "vault update" reinstalls the package from GitHub; every start
-- checks once whether a newer version is published (one line if so, nothing when offline).
-- Without /install.lua (a package copied in by hand) the check says nothing; update says how to get it.
local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

-- "vault install" writes a startup.lua that runs vault after every reboot. A startup.lua this
-- program did not write (its first line is not the mark) is kept unless "install force" is given.
-- The mark is vault.commands' (its `restart` command checks the same line); required only here so that
-- `vault update` still works when the package is half installed.
local STARTUP_FILE = "startup.lua"

local function installStartup(force)
  local STARTUP_MARK = require("vault.commands").STARTUP_MARK
  if fs.exists(STARTUP_FILE) then
    local handle = fs.open(STARTUP_FILE, "r")
    local text = handle and handle.readAll() or ""
    if handle then handle.close() end
    if text:sub(1, #STARTUP_MARK + 1) ~= STARTUP_MARK .. "\n" and not force then
      print("startup.lua already exists and was not written by vault.")
      print("Keep it, or replace it with: vault install force")
      return
    end
  end
  local handle = fs.open(STARTUP_FILE, "w")
  if not handle then
    print("Cannot write startup.lua")
    return
  end
  handle.write(STARTUP_MARK .. "\nshell.run(\"vault\")\n")
  handle.close()
  print("Installed startup.lua: vault starts after every reboot.")
end

if args[1] == "install" then
  installStartup(args[2] == "force")
  return
elseif args[1] == "update" then
  installer("vault")
  return
elseif args[1] ~= nil then
  print("Usage: vault [install [force] | update]")
  return
end
installer("check", "vault")

local extensions, names = require("vault.extensions").find()
if #names > 0 then
  print("Extensions: " .. table.concat(names, ", "))
end
require("vault.main").run(extensions)
