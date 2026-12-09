local stream = require("src.lib.state_stream")

local M = {}

local serialize = textutils.serialize or textutils.serialise
local unserialize = textutils.unserialize or textutils.unserialise

local function copy(value)
  if type(value) ~= "table" then
    return value
  end

  local out = {}
  for key, inner in pairs(value) do
    out[key] = copy(inner)
  end
  return out
end

local function ensureParent(path)
  local dir = fs.getDir(path)
  if dir ~= "" and not fs.exists(dir) then
    fs.makeDir(dir)
  end
end

function M.load(path, defaults)
  -- A crash between M.save's delete and move leaves only the temp file; recover from it.
  if not fs.exists(path) and fs.exists(path .. ".tmp") then
    path = path .. ".tmp"
  end

  if not fs.exists(path) then
    return copy(defaults or {})
  end

  local handle = fs.open(path, "r")
  if not handle then
    return copy(defaults or {})
  end

  -- The line format (state_stream) is told apart by its header; anything else is the
  -- textutils.serialize format older saves (and opts.stream = false) use.
  local first = handle.readLine()
  local ok, data
  if first == stream.HEADER then
    ok, data = pcall(stream.read, handle)
    if not ok and data == stream.TERMINATED then
      handle.close()
      error(data, 0) -- ctrl+T while loading: stop, never fall back to empty defaults
    end
  else
    local rest = handle.readAll()
    ok, data = pcall(unserialize, (first or "") .. "\n" .. (rest or ""))
  end
  handle.close()

  if ok and type(data) == "table" then
    return data
  end

  return copy(defaults or {})
end

-- Writes data atomically: a temp file, then a rename. opts.stream: the compact line
-- format (state_stream) that yields while it writes, for tables that may grow large;
-- otherwise textutils.serialize. A value that cannot be saved returns false, err and
-- leaves the old file in place.
function M.save(path, data, opts)
  ensureParent(path)

  local tempPath = path .. ".tmp"
  local handle = fs.open(tempPath, "w")
  if not handle then
    return false, "Unable to write " .. tempPath
  end

  local ok, err
  if opts and opts.stream then
    ok, err = pcall(stream.write, handle, data)
  else
    ok, err = pcall(function()
      handle.write(serialize(data))
    end)
  end
  handle.close()
  if not ok then
    fs.delete(tempPath)
    if err == stream.TERMINATED then
      error(err, 0) -- ctrl+T while saving: the old file stays, the program stops
    end
    return false, tostring(err)
  end

  if fs.exists(path) then
    fs.delete(path)
  end
  fs.move(tempPath, path)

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
