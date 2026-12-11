-- installer_call: how the route programs reach the installer (/install.lua). It needs no library, so
-- "update" can run before the turtle_lib / ui_lib guards: update is how a player repairs an old install.
-- run("route_turtle") reinstalls the package; run("check", "route_turtle") is the quiet startup check.
-- Without /install.lua (a package copied in by hand) the check says nothing; update says how to get it.
-- run() has a second copy in storage_crafter/storage_crafter.lua (a package cannot share a file with
-- another, and update must run before any library): change both together.
local M = {}

function M.run(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

-- The guard of route_turtle and route_remote: an installer from before dependencies installs the package
-- without its libraries once. `modules` are one require per library, checked in order; returns the one
-- line to print for the first missing library ("<library> is missing: run `install <program>` once
-- more"), or nil when all are there. requireFn is the caller's `require` (the caller's environment).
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
