local stream = require("turtle_lib.state_stream")
local copy = require("turtle_lib.util").copy

local M = {}

local serialize = textutils.serialize or textutils.serialise
local unserialize = textutils.unserialize or textutils.unserialise

local function checkTerminated(ok, err)
  if not ok and err == stream.TERMINATED then
    error(err, 0)
  end
end

local function ensureParent(path)
  local dir = fs.getDir(path)
  if dir ~= "" and not fs.exists(dir) then
    fs.makeDir(dir)
  end
end

local function readCandidate(path, strict)
  local ok, exists = pcall(fs.exists, path)
  checkTerminated(ok, exists)
  if not ok then
    if not strict then error(exists, 0) end
    return nil, "unreadable"
  end
  if not exists then
    return nil, "missing"
  end

  local opened, handle = pcall(function()
    if not fs.isDir(path) then
      return fs.open(path, "r")
    end
  end)
  checkTerminated(opened, handle)
  if not opened and not strict then error(handle, 0) end
  if not opened or not handle then
    return nil, "unreadable"
  end

  -- Legacy load only caught exceptions inside the stream decoder and unserialize.
  local reading, streamed = false, false
  local function read(method)
    reading = true
    local value = method()
    reading = false
    return value
  end
  local decoded, data = pcall(function()
    local first = read(handle.readLine)
    if first == stream.HEADER then
      streamed = true
      return stream.read({ readLine = function() return read(handle.readLine) end }, { strict = strict })
    end
    -- Older saves and opts.stream = false use textutils.serialize.
    return unserialize((first or "") .. "\n" .. (read(handle.readAll) or ""))
  end)
  local closed, closeErr = pcall(handle.close)
  checkTerminated(decoded, data)
  checkTerminated(closed, closeErr)
  if not strict then
    if reading and not streamed then error(data, 0) end
    if not closed then error(closeErr, 0) end
  end
  if reading or not closed then
    return nil, "unreadable"
  end
  if not decoded or type(data) ~= "table" then
    return nil, "invalid"
  end
  return data
end

-- Reads one candidate so callers can distinguish first setup from a damaged save.
function M.readCandidate(path)
  return readCandidate(path, true)
end

function M.load(path, defaults)
  local data, reason = readCandidate(path, false)
  -- Between M.save's delete and move, a crash can leave only the temp file.
  if reason == "missing" then
    data = readCandidate(path .. ".tmp", false)
  end
  return data or copy(defaults or {})
end

-- Writes data atomically: a temp file, then a rename. opts.stream: the compact line
-- format (state_stream) that yields while it writes, for tables that may grow large;
-- otherwise textutils.serialize. A value that cannot be saved returns false, err and
-- leaves the old snapshot in place. If replacement fails after deleting the main
-- file, the fully written temp remains available for recovery.
function M.save(path, data, opts)
  local tempPath = path .. ".tmp"
  local opened, handle, openErr = pcall(function()
    ensureParent(path)
    if fs.isDir(path) or fs.isDir(tempPath) then
      return nil, "State path is a directory"
    end
    -- Restore a previous temp-only snapshot before opening the temp for writing.
    if not fs.exists(path) and fs.exists(tempPath) then
      fs.move(tempPath, path)
    end
    return fs.open(tempPath, "w")
  end)
  checkTerminated(opened, handle)
  if not opened then
    return false, tostring(handle)
  end
  if not handle then
    return false, openErr or ("Unable to write " .. tempPath)
  end

  local ok, err
  if opts and opts.stream then
    ok, err = pcall(stream.write, handle, data)
  else
    ok, err = pcall(function()
      handle.write(serialize(data))
    end)
  end
  local closed, closeErr = pcall(handle.close)
  if not ok or not closed then
    local removed, removeErr = pcall(fs.delete, tempPath)
    checkTerminated(ok, err)
    checkTerminated(closed, closeErr)
    checkTerminated(removed, removeErr)
    if not ok then return false, tostring(err) end
    return false, tostring(closeErr)
  end

  local replaced, replaceErr = pcall(function()
    if fs.exists(path) then
      fs.delete(path)
    end
    fs.move(tempPath, path)
  end)
  checkTerminated(replaced, replaceErr)
  if not replaced then
    return false, tostring(replaceErr)
  end
  return true
end

function M.update(path, defaults, updater)
  local data = M.load(path, defaults)
  local result = updater(data)
  local ok, err = M.save(path, data)
  if not ok then
    return nil, err
  end
  return result or data
end

function M.clear(path)
  -- Also drop the temp file, or M.load would recover the cleared data from it.
  if fs.exists(path) then
    fs.delete(path)
  end
  if fs.exists(path .. ".tmp") then
    fs.delete(path .. ".tmp")
  end
end

return M
