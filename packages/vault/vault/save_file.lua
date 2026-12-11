-- One atomic file write for vault's saved files (stock targets, taught recipes): write path.tmp,
-- read it back to verify, move the old file to path.bak, move the tmp into place, drop the .bak.
-- A failure puts the old file back (the tmp copy stays as a recovery source).
-- A crash between the two moves leaves only path.bak: M.read finds it. M.read also falls back to path.bak
-- when path exists but its caller cannot use it (garbled); the next save then replaces path and keeps the
-- good path.bak (see M.save's replaceBad).
local M = {}

local function readText(path)
  local handle = fs.open(path, "r")
  if not handle then
    return nil
  end
  local text = handle.readAll()
  handle.close()
  return text
end

-- When path.bak was last written, for a notice: "from N minutes ago" (hours, days) when the file system
-- says (fs.attributes, CC: Tweaked), else "from an earlier save".
local function backupWhen(bak)
  local ok, attributes = pcall(fs.attributes, bak)
  local modified = ok and type(attributes) == "table" and tonumber(attributes.modified) or nil
  local nowOk, now = pcall(os.epoch, "utc")
  if not modified or not nowOk or type(now) ~= "number" or modified <= 0 then
    return "from an earlier save"
  end
  local minutes = math.max(0, math.floor((now - modified) / 60000))
  local function ago(n, unit)
    return "from " .. n .. " " .. unit .. (n == 1 and "" or "s") .. " ago"
  end
  if minutes < 60 then
    return ago(minutes, "minute")
  elseif minutes < 60 * 48 then
    return ago(math.floor(minutes / 60), "hour")
  end
  return ago(math.floor(minutes / 1440), "day")
end

-- Reads path for a caller that knows what a usable file is: use(text) returns the parsed value, or nil when
-- the text is unusable (garbled). Without use, any text read is usable (the text itself is returned).
-- Returns value, info:
--   from path:      info = { source = path }
--   from path.bak:  when path is missing (a crash between save's two moves) or unusable and path.bak is
--                   usable: info = { source = path .. ".bak", backup = true, mainBad = (path existed),
--                   when = "from 5 minutes ago" or "from an earlier save" }
--   neither usable: nil, { source = the file that was tried last (path when it exists, else path.bak) },
--                   or nil, nil when neither file exists.
-- Nothing is deleted or moved.
function M.read(path, use)
  use = use or function(text) return text end
  local bak = path .. ".bak"
  local mainExists = fs.exists(path)
  if mainExists then
    local text = readText(path)
    local value = text ~= nil and use(text) or nil
    if value ~= nil then
      return value, { source = path }
    end
  end
  if fs.exists(bak) then
    local text = readText(bak)
    local value = text ~= nil and use(text) or nil
    if value ~= nil then
      return value, { source = bak, backup = true, mainBad = mainExists, when = backupWhen(bak) }
    end
    return nil, { source = mainExists and path or bak }
  end
  if mainExists then
    return nil, { source = path }
  end
  return nil, nil
end

-- True for file data written by a newer program: a table whose version is a number above `version` (the
-- caller's supported version). Such a file is never garbled, whatever its shape: it is read-only and is
-- never passed over for an older backup.
function M.isNewer(data, version)
  return type(data) == "table" and type(data.version) == "number" and data.version > version
end

-- Only path.bak, through use (as in M.read): the value, or nil when it is missing or unusable. For a caller
-- that keeps the main file (a newer one) but still wants what the backup knows (station names to exclude).
function M.readBackup(path, use)
  local bak = path .. ".bak"
  if not fs.exists(bak) then
    return nil
  end
  local text = readText(bak)
  if text == nil then
    return nil
  end
  return (use or function(value) return value end)(text)
end

-- Returns true, or false and a message. opts.replaceBad: path holds an unusable file and path.bak is the
-- good copy the caller loaded (M.read's info.mainBad): path is replaced without being moved over path.bak,
-- and path.bak is kept, so a failure at any point leaves the good copy where M.read finds it.
function M.save(path, text, opts)
  local tmp, bak = path .. ".tmp", path .. ".bak"
  local handle, reason = fs.open(tmp, "w")
  if not handle then
    return false, "cannot write " .. path .. ": " .. tostring(reason)
  end
  handle.write(text)
  handle.close()
  local check = fs.open(tmp, "r")
  local written = check and check.readAll()
  if check then
    check.close()
  end
  if written ~= text then
    pcall(fs.delete, tmp)
    return false, "cannot write " .. path .. ": verify failed"
  end
  if opts and opts.replaceBad then
    local ok, err = pcall(function()
      if fs.exists(path) then
        fs.delete(path)
      end
      fs.move(tmp, path)
    end)
    if not ok then
      return false, "cannot write " .. path .. ": " .. tostring(err)
    end
    return true
  end
  local ok, err = pcall(function()
    if fs.exists(path) then
      if fs.exists(bak) then
        fs.delete(bak)
      end
      fs.move(path, bak)
    end
    fs.move(tmp, path)
  end)
  if not ok then
    pcall(function()
      if not fs.exists(path) and fs.exists(bak) then
        fs.move(bak, path)
      end
    end)
    return false, "cannot write " .. path .. ": " .. tostring(err)
  end
  pcall(fs.delete, bak)
  return true
end

return M
