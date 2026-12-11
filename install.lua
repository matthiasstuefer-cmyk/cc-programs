-- program: install
-- target: computer | turtle | pocket
-- usage: install [package...] | install all | install list | install check <package>
-- requires: the http API (on by default)
--
-- Installs Shaka's programs from the public dist repo on GitHub onto this computer's root, the way
-- `npm run pack` lays them out. First time: wget run <base>install.lua. Without arguments it shows a
-- checklist of every package (installed ones ticked, so Enter updates them); `install all` installs
-- every package, `install <package>` just those named. It keeps a copy of itself in the root.
-- `install check <package>` is what the programs run at startup: one line when the index has a
-- newer version than the one installed here, else (also offline) nothing. Every file of a package
-- is downloaded before any is written, so a failed download leaves the old install as it was. Files a
-- previous install of the package wrote but the new one no longer has are deleted; files nobody
-- installed (config, saved data) are never touched. GitHub's raw files can lag a push by a few
-- minutes. A package may list `requires` (libraries) in the index: they are installed with it (all
-- downloads first, then all writes), skipped when already installed at the published version, and
-- `check` also names an outdated one. Libraries are not offered in the checklist.

local BASE = "https://raw.githubusercontent.com/Shakpie/cc-programs/main/" -- filled in by `npm run dist`
local STATE_PATH = "/.install.dat" -- { version = 1, packages = { [name] = { files = { path, ... }, version, requires = { name, ... }?, requiredBy = { name, ... }? } } }
local CHECK_TIMEOUT = 3 -- seconds the startup check may hold a program up
local STATE_VERSION = 1

local args = { ... }

local function fail(message)
  printError(message)
  error() -- ends the program without a traceback
end

-- timeout: seconds, or nil for CC's default.
local function get(path, timeout)
  local response, err = http.get({ url = BASE .. path, binary = true, timeout = timeout })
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

-- Returns the state, or nil and why it cannot be read.
local function readState()
  if not fs.exists(STATE_PATH) then
    return { version = STATE_VERSION, packages = {} }
  end
  local handle = fs.open(STATE_PATH, "r")
  local data = textutils.unserialize(handle.readAll() or "")
  handle.close()
  if type(data) ~= "table" or data.version ~= STATE_VERSION or type(data.packages) ~= "table" then
    return nil, STATE_PATH .. " is unreadable or from a newer installer; delete it to start over"
  end
  return data
end

local function loadState()
  local state, err = readState()
  if not state then fail(err) end
  return state
end

local function saveState(state)
  local handle = fs.open(STATE_PATH, "w")
  if not handle then fail("Cannot write " .. STATE_PATH) end
  handle.write(textutils.serialize(state))
  handle.close()
end

-- Returns the index, or nil and why it cannot be loaded.
local function readIndex(timeout)
  local body, err = get("index.json", timeout)
  if not body then return nil, "Cannot load the package index (" .. err .. ")" end
  local index = textutils.unserializeJSON(body)
  if type(index) ~= "table" or index.version ~= 1 or type(index.packages) ~= "table" then
    return nil, "The package index is not one this installer understands; run it again with wget run"
  end
  return index
end

local function loadIndex()
  local index, err = readIndex()
  if not index then fail(err) end
  return index
end

-- The startup check: never fails and never holds a program up longer than CHECK_TIMEOUT.
-- Only packages this installer installed are checked (a copied-in package has no version here).
local function check(names)
  local state = http and readState()
  local mine = {}
  for _, name in ipairs(names) do
    if state and state.packages[name] then mine[#mine + 1] = name end
  end
  if #mine == 0 then return end
  local index = readIndex(CHECK_TIMEOUT)
  if not index then return end
  for _, name in ipairs(mine) do
    local info = index.packages[name]
    if type(info) == "table" and info.version ~= nil and info.version ~= state.packages[name].version then
      print("Update available for " .. name .. ": run install " .. name)
    end
    if type(info) == "table" and type(info.requires) == "table" then
      for _, dep in ipairs(info.requires) do
        local depInfo = index.packages[dep]
        local have = state.packages[dep]
        if type(depInfo) == "table" and depInfo.version ~= nil and (not have or have.version ~= depInfo.version) then
          print("Update available for " .. dep .. ": run install " .. name)
        end
      end
    end
  end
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
    local mark = (state.packages[name] and " (installed)" or "") .. (info.library and " (library)" or "")
    print(name .. mark .. ": " .. tostring(info.description or ""))
  end
end

-- The checklist: returns the ticked package names, or nil when the player quits. Fits a pocket
-- computer (26x20) and a turtle (39x13); the list scrolls when it is longer than the screen.
local function choose(index, state)
  local names = {}
  for _, name in ipairs(sortedNames(index.packages)) do
    if not index.packages[name].library then names[#names + 1] = name end
  end
  if #names == 0 then return {} end
  local ticked = {}
  for _, name in ipairs(names) do ticked[name] = state.packages[name] ~= nil end
  local cursor, top = 1, 1
  local width, height = term.getSize()
  local rows = math.max(1, height - 4) -- title, description and two help lines
  local color = term.isColor()
  local function line(y, text, fg)
    term.setCursorPos(1, y)
    if color then term.setTextColor(fg or colors.white) end
    term.write(string.sub(text, 1, width))
  end
  while true do
    if cursor < top then top = cursor elseif cursor >= top + rows then top = cursor - rows + 1 end
    term.setBackgroundColor(colors.black)
    term.clear()
    line(1, "Install or update:", colors.yellow)
    for i = top, math.min(#names, top + rows - 1) do
      local name = names[i]
      local text = (i == cursor and ">" or " ") .. (ticked[name] and "[x] " or "[ ] ") .. name
        .. (state.packages[name] and " *" or "")
      line(1 + i - top + 1, text, i == cursor and colors.white or colors.lightGray)
    end
    line(height - 2, tostring(index.packages[names[cursor]].description or ""), colors.gray)
    line(height - 1, "Space tick  A all  * installed", colors.gray)
    line(height, "Enter install  Q quit", colors.gray)
    local _, key = os.pullEvent("key")
    if key == keys.up then
      cursor = cursor > 1 and cursor - 1 or #names
    elseif key == keys.down then
      cursor = cursor < #names and cursor + 1 or 1
    elseif key == keys.space then
      ticked[names[cursor]] = not ticked[names[cursor]]
    elseif key == keys.a then
      for _, name in ipairs(names) do ticked[name] = true end
    elseif key == keys.enter or key == keys.q then
      sleep(0) -- drops the char event of q, so it is not typed into the shell afterwards
      term.setTextColor(colors.white)
      term.clear()
      term.setCursorPos(1, 1)
      if key == keys.q then return nil end
      local picked = {}
      for _, name in ipairs(names) do
        if ticked[name] then picked[#picked + 1] = name end
      end
      return picked
    end
  end
end

local function packageInfo(index, name)
  local info = index.packages[name]
  if type(info) ~= "table" or type(info.files) ~= "table" then return nil end
  return info
end

-- Returns the packages needed for `names` in install order (dependencies first, each once), or nil
-- and why. Unknown names and cycles are errors.
local function closure(index, names)
  local order, done, visiting = {}, {}, {}
  local function visit(name, parent, trail)
    local info = packageInfo(index, name)
    if not info then
      if parent then
        return "Package " .. parent .. " requires " .. name .. ", which is not in the package index; nothing was changed"
      end
      return "No package " .. name .. ". Available: " .. table.concat(sortedNames(index.packages), ", ")
    end
    if done[name] then return end
    if visiting[name] then
      return "Dependency cycle: " .. table.concat(trail, " -> ") .. " -> " .. name .. "; nothing was changed"
    end
    visiting[name] = true
    trail[#trail + 1] = name
    for _, dep in ipairs(type(info.requires) == "table" and info.requires or {}) do
      local why = visit(dep, name, trail)
      if why then return why end
    end
    trail[#trail] = nil
    visiting[name] = nil
    done[name] = true
    order[#order + 1] = name
  end
  for _, name in ipairs(names) do
    local why = visit(name, nil, {})
    if why then return nil, why end
  end
  return order
end

-- Downloads every file of a package; nothing is written.
local function fetch(index, name)
  local info = index.packages[name]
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
  return downloads
end

-- True when `name` is installed here at the published version with all its files.
local function current(state, name, info)
  local have = state.packages[name]
  if not have or have.version ~= info.version then return false end
  for _, path in ipairs(have.files or {}) do
    if not fs.exists(path) then return false end
  end
  return true
end

local function removeName(list, name)
  local kept = {}
  for _, entry in ipairs(list or {}) do
    if entry ~= name then kept[#kept + 1] = entry end
  end
  return kept
end

local function addName(list, name)
  local result = removeName(list, name)
  result[#result + 1] = name
  table.sort(result)
  return result
end

local function apply(state, name, downloads, info)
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
  local record = { files = files, version = info.version, requiredBy = old and old.requiredBy }
  if type(info.requires) == "table" and #info.requires > 0 then record.requires = { table.unpack(info.requires) } end
  -- A dependency this package no longer asks for forgets it.
  for _, dep in ipairs(old and old.requires or {}) do
    local stillAsked = false
    for _, now in ipairs(record.requires or {}) do
      if now == dep then stillAsked = true end
    end
    if not stillAsked and state.packages[dep] then
      local rest = removeName(state.packages[dep].requiredBy, name)
      state.packages[dep].requiredBy = #rest > 0 and rest or nil
    end
  end
  state.packages[name] = record
  saveState(state)
  print("Installed " .. name .. (info.note and (": " .. info.note) or ""))
end

-- Records which installed package asked for each library it requires.
local function link(index, state, order)
  for _, name in ipairs(order) do
    local info = index.packages[name]
    for _, dep in ipairs(type(info.requires) == "table" and info.requires or {}) do
      local have = state.packages[dep]
      if have then have.requiredBy = addName(have.requiredBy, name) end
    end
  end
  saveState(state)
end

if args[1] == "check" then
  check({ select(2, ...) })
  return
end
if not http then
  fail("The http API is off; enable it in the server's computercraft config")
end
local index = loadIndex()
local state = loadState()
if args[1] == "list" then
  list(index, state)
  return
end

local names = args
if #args == 0 then
  names = choose(index, state)
  if not names then return end
  if #names == 0 then
    print("Nothing ticked, nothing installed")
    return
  end
elseif args[1] == "all" then
  names = sortedNames(index.packages)
end

local order, why = closure(index, names)
if not order then fail(why) end
local requested = {}
for _, name in ipairs(names) do requested[name] = true end
local plan = {}
for _, name in ipairs(order) do
  if requested[name] or not current(state, name, index.packages[name]) then plan[#plan + 1] = name end
end

-- Keep this installer current, so `install` works later without wget.
local self = get("install.lua")
if self then writeFile("install.lua", self) end

-- Every download comes before the first write.
local downloads = {}
for _, name in ipairs(plan) do downloads[name] = fetch(index, name) end
for _, name in ipairs(plan) do apply(state, name, downloads[name], index.packages[name]) end
link(index, state, order)
