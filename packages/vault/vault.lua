-- program: vault
-- target: computer
-- usage: vault [update]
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
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/matthiasstuefer-cmyk/cc-programs/main/install.lua")
  end
end

if args[1] == "update" then
  installer("vault")
  return
end
installer("check", "vault")

local extensions, names = require("vault.extensions").find()
if #names > 0 then
  print("Extensions: " .. table.concat(names, ", "))
end
require("vault.main").run(extensions)
