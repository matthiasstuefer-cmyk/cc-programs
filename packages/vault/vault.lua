-- program: vault
-- target: computer
-- usage: vault
-- requires: storage_terminal peripheral and inventory peripherals (chests) on a wired modem network
--
-- The full storage program: everything the ROM storage_demo does, plus per-player pins, a config
-- file (/.storage_demo.dat: theme, promptSteps, statusScale, chests), folder tiles, the wireless
-- relay and the extension hooks other packages build on. Installed extensions load by themselves:
-- every package folder beside vault/ that holds a vault_extension.lua (storage_crafter/ adds
-- crafting). Install the content of the vault package onto a computer root.
-- The API is documented in: help storage_terminal

local extensions, names = require("vault.extensions").find()
if #names > 0 then
  print("Extensions: " .. table.concat(names, ", "))
end
require("vault.main").run(extensions)
