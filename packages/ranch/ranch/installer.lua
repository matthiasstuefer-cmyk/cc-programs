-- ranch.installer: the one call into /install.lua. `ranch update` uses it before any library is loaded (an install that lost
-- a library must still repair itself), and the service's startup check uses it through ui_lib.app.updateLines.
--   installer.call(...) -> boolean | nil    runs `/install.lua ...`; nil when there is no installer here
-- With no /install.lua the check says nothing (a computer without the installer is not out of date) and every other call prints
-- the wget line that fetches it.
local M = {}

function M.call(...)
  if fs.exists("/install.lua") then
    return shell.run("/install.lua", ...)
  elseif (...) ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

return M
