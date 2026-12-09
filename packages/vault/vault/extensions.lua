-- Finds the extensions installed beside vault: every package folder next to vault's own that holds a
-- vault_extension.lua (for example storage_crafter/vault_extension.lua) is one, required as
-- "<folder>.vault_extension". Installing a package turns its extension on; deleting the folder
-- turns it off. A file that cannot be loaded costs one printed line, and vault runs without it.
local M = {}

local FILE = "vault_extension.lua"

-- CC's require errors list every searched path on extra lines; one line is enough here.
local function firstLine(err)
  return string.match(tostring(err), "^[^\r\n]*")
end

-- The folder that holds vault's own module folder (the computer root on a normal install), found
-- the way require finds vault.main, so vault installed in a subfolder still finds its neighbours.
function M.root()
  local search = type(package) == "table" and package.searchpath
  local path = search and search("vault.main", package.path)
  if not path then return "" end
  return fs.getDir(fs.getDir(path))
end

-- Requires every extension under `root` (default M.root()), in folder name order.
-- Returns the extension tables and the names of the folders they came from.
function M.find(root)
  root = root or M.root()
  local found = fs.find(fs.combine(root, "*/" .. FILE))
  table.sort(found)
  local list, names = {}, {}
  for _, path in ipairs(found) do
    local folder = fs.getName(fs.getDir(path))
    -- A folder name with a dot would not round-trip through require; skip it with a line.
    if string.find(folder, ".", 1, true) then
      print("Extension " .. folder .. " not loaded: folder names must not contain a dot")
    else
      local ok, ext = pcall(require, folder .. ".vault_extension")
      if ok then
        list[#list + 1] = ext
        names[#names + 1] = folder
      else
        print("Extension " .. folder .. " not loaded: " .. firstLine(ext))
      end
    end
  end
  return list, names
end

return M
