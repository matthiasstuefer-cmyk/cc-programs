-- remote.store: the computer ids this remote has paired with, in /.remote.dat as { v = 1, ids = { ... } }.
-- Only for marking machines in the list: the machine's own trust file decides who may command it, so a
-- stale or missing entry costs a "not paired" reply, never access. A missing, damaged or newer file loads
-- as an empty list; a newer file is never overwritten. CC Lua 5.1.
local M = {}

M.V = 1
M.PATH = "/.remote.dat"
M.MAX_IDS = 64
local MAX_FILE = 2048

local Store = {}
Store.__index = Store

local function validId(id)
  return type(id) == "number" and id == math.floor(id) and id >= 0 and id < 2 ^ 31
end

-- ids, or nil, "missing" | "invalid" | "newer"
local function read(path)
  if not fs.exists(path) then return nil, "missing" end
  if fs.isDir(path) or fs.getSize(path) > MAX_FILE then return nil, "invalid" end
  local opened, handle = pcall(fs.open, path, "r")
  if not opened or not handle then return nil, "invalid" end
  local read_ok, content = pcall(handle.readAll)
  pcall(handle.close)
  if not read_ok or type(content) ~= "string" then return nil, "invalid" end
  local decoded, data = pcall(textutils.unserialize, content)
  if not decoded or type(data) ~= "table" or type(data.v) ~= "number" then return nil, "invalid" end
  if data.v > M.V then return nil, "newer" end
  if data.v ~= M.V or type(data.ids) ~= "table" then return nil, "invalid" end
  local ids, seen = {}, {}
  for i = 1, #data.ids do
    local id = data.ids[i]
    if not validId(id) then return nil, "invalid" end
    if not seen[id] and #ids < M.MAX_IDS then
      seen[id] = true
      ids[#ids + 1] = id
    end
  end
  return ids
end

-- Never raises. store.locked is true when the file is from a newer version (changes are refused).
function M.load(path)
  path = path or M.PATH
  local ids, reason = read(path)
  return setmetatable({ path = path, ids = ids or {}, locked = reason == "newer" }, Store)
end

function Store:has(id)
  for _, v in ipairs(self.ids) do
    if v == id then return true end
  end
  return false
end

function Store:count()
  return #self.ids
end

function Store:save()
  if self.locked then return false, "locked" end
  local temp = self.path .. ".tmp"
  local opened, handle = pcall(fs.open, temp, "w")
  if not opened or not handle then return false, "cannot save" end
  local wrote = pcall(handle.write, textutils.serialize({ v = M.V, ids = self.ids }))
  local closed = pcall(handle.close)
  if not wrote or not closed then
    pcall(fs.delete, temp)
    return false, "cannot save"
  end
  local moved = pcall(function()
    if fs.exists(self.path) then fs.delete(self.path) end
    fs.move(temp, self.path)
  end)
  if not moved then return false, "cannot save" end
  return true
end

-- Adds or removes an id and saves; a failed save leaves the list as it was.
function Store:set(id, paired)
  if not validId(id) then return false, "bad id" end
  if self.locked then return false, "locked" end
  if self:has(id) == paired then return true end
  local old = self.ids
  local ids = {}
  for _, v in ipairs(old) do
    if v ~= id then ids[#ids + 1] = v end
  end
  if paired then
    if #ids >= M.MAX_IDS then table.remove(ids, 1) end
    ids[#ids + 1] = id
  end
  self.ids = ids
  local ok, reason = self:save()
  if not ok then self.ids = old end
  return ok, reason
end

return M
