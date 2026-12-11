-- crop_farm.installer: how crop_farm reaches the installer (/install.lua). It needs no library, so
-- "update" can run before the turtle_lib / ui_lib guards: update is how a player repairs an old install.
-- call("crop_farm") reinstalls the package; call("check", "crop_farm") is the quiet startup check.
-- Without /install.lua (a package copied in by hand) the check says nothing; update says how to get it.
local M = {}

-- Runs the installer with the arguments. true when it ran, false when there is no /install.lua (then
-- everything but the quiet "check" prints the one line that says how to get it).
function M.call(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
    return true
  end
  if ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
  return false
end

-- The one line to print for the first library of `modules` that does not load ("<library> is missing:
-- run `install <program>` once more"), or nil when all are there. requireFn is the caller's `require`.
function M.guard(program, modules, requireFn)
  requireFn = requireFn or require
  for _, module in ipairs(modules) do
    if not pcall(requireFn, module) then
      return module:match("^[^.]+") .. " is missing: run `install " .. program .. "` once more"
    end
  end
  return nil
end

return M
