-- program: install
-- target: computer | turtle | pocket
-- usage: install <package> [package...] | install list
-- requires: the http API (on by default)
--
-- Installs Shaka's programs from the public dist repo on GitHub onto this computer's root, the way
-- `npm run pack` lays them out. First time: wget run <base>install.lua <package>. Afterwards
-- `install <package>` updates it (this file updates itself too). Every file of a package is
-- downloaded before any is written, so a failed download leaves the old install as it was. Files a
-- previous install of the package wrote but the new one no longer has are deleted; files nobody
-- installed (config, saved data) are never touched. GitHub's raw files can lag a push by a few
-- minutes.

local BASE = "https://raw.githubusercontent.com/matthiasstuefer-cmyk/cc-programs/main/" -- filled in by `npm run dist`
local STATE_PATH = "/.install.dat" -- { version = 1, packages = { [name] = { files = { path, ... } } } }
local STATE_VERSION = 1

local args = { ... }

local function fail(message)
  printError(message)
  error() -- ends the program without a traceback
end

local function get(path)
  local response, err = http.get(BASE .. path, nil, true)
  if not response then
    return nil, err or "no response"
  end
  local body = response.readAll()
  local code = response.getResponseCode()
  response.close()
  if code ~= 200 then
    return nil, "HTTP " .. tostring(code)
  end
  return body
end

-- A path from the index must stay inside the computer root and off the ROM.
local function safePath(path)
  if type(path) ~= "string" or path == "" or string.find(path, "\\", 1, true) then return nil end
  if string.sub(path, 1, 1) == "/" or string.find(path, "..", 1, true) then return nil end
  local combined = fs.combine("", path)
  if combined == "" or combined == "rom" or string.sub(combined, 1, 4) == "rom/" then return nil end
  return combined
end

local function loadState()
  if not fs.exists(STATE_PATH) then
    return { version = STATE_VERSION, packages = {} }
  end
  local handle = fs.open(STATE_PATH, "r")
  local data = textutils.unserialize(handle.readAll() or "")
  handle.close()
  if type(data) ~= "table" or data.version ~= STATE_VERSION or type(data.packages) ~= "table" then
    fail(STATE_PATH .. " is unreadable or from a newer installer; delete it to start over")
  end
  return data
end

local function saveState(state)
  local handle = fs.open(STATE_PATH, "w")
  if not handle then fail("Cannot write " .. STATE_PATH) end
  handle.write(textutils.serialize(state))
  handle.close()
end

local function loadIndex()
  local body, err = get("index.json")
  if not body then fail("Cannot load the package index (" .. err .. ")") end
  local index = textutils.unserializeJSON(body)
  if type(index) ~= "table" or index.version ~= 1 or type(index.packages) ~= "table" then
    fail("The package index is not one this installer understands; run it again with wget run")
  end
  return index
end

local function writeFile(path, content)
  local dir = fs.getDir(path)
  if dir ~= "" and not fs.exists(dir) then fs.makeDir(dir) end
  local handle = fs.open(path, "wb")
  if not handle then fail("Cannot write " .. path) end
  handle.write(content)
  handle.close()
end

local function sortedNames(map)
  local names = {}
  for name in pairs(map) do names[#names + 1] = name end
  table.sort(names)
  return names
end

local function list(index, state)
  for _, name in ipairs(sortedNames(index.packages)) do
    local info = index.packages[name]
    local mark = state.packages[name] and " (installed)" or ""
    print(name .. mark .. ": " .. tostring(info.description or ""))
  end
end

local function install(index, state, name)
  local info = index.packages[name]
  if type(info) ~= "table" or type(info.files) ~= "table" then
    fail("No package " .. name .. ". Available: " .. table.concat(sortedNames(index.packages), ", "))
  end
  local downloads = {}
  for i, file in ipairs(info.files) do
    local path = safePath(file)
    if not path then fail("Refusing unsafe path in the index: " .. tostring(file)) end
    write(string.format("\r%s: %d/%d files", name, i, #info.files))
    local body, err = get("packages/" .. name .. "/" .. path)
    if not body then
      print()
      fail("Download of " .. path .. " failed (" .. err .. "); nothing was changed")
    end
    downloads[#downloads + 1] = { path = path, body = body }
  end
  print()
  local keep = {}
  for _, download in ipairs(downloads) do
    writeFile(download.path, download.body)
    keep[download.path] = true
  end
  local old = state.packages[name]
  for _, path in ipairs(old and old.files or {}) do
    if not keep[path] and fs.exists(path) and not fs.isDir(path) then
      fs.delete(path)
      print("Removed " .. path)
    end
  end
  local files = {}
  for _, download in ipairs(downloads) do files[#files + 1] = download.path end
  state.packages[name] = { files = files }
  saveState(state)
  print("Installed " .. name .. (info.note and (": " .. info.note) or ""))
end

if not http then
  fail("The http API is off; enable it in the server's computercraft config")
end
if #args == 0 then
  print("Usage: install <package> [package...] | install list")
  return
end

local index = loadIndex()
local state = loadState()
if args[1] == "list" then
  list(index, state)
  return
end

-- Keep this installer current, so `install <package>` works later without wget.
local self = get("install.lua")
if self then writeFile("install.lua", self) end

for _, name in ipairs(args) do
  install(index, state, name)
end
