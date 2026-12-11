-- net_lib.trust: the list of computer ids allowed to send commands to this machine, in a small file.
--
--   local t = trust.load("/.net_lib_trust.dat")   -- { v = 1, ids = { 5, 9 } }; never raises
--   t:has(5)   t:add(5) -> ok, reason ("full" | "locked" | "cannot save")   t:remove(5)   t:clear()   t:list()
--
-- At most MAX_IDS ids. A missing file is an empty list. A damaged file falls back to the .bak copy, else
-- loads empty with t.warning set. A file from a newer version loads empty and is never overwritten
-- (changes return false, "locked"). Saves are atomic: write .tmp, read it back, move the old file to .bak,
-- move .tmp into place, verify, drop .bak (the same pattern as steward's config.save). CC Lua 5.1.
local M = {}

M.V = 1
M.MAX_IDS = 8
local MAX_FILE = 1024

local Trust = {}
Trust.__index = Trust

local function readContent(path)
  if not fs.exists(path) then return nil, "missing" end
  if fs.isDir(path) or fs.getSize(path) > MAX_FILE then return nil, "invalid" end
  local opened, handle = pcall(fs.open, path, "r")
  if not opened or not handle then return nil, "invalid" end
  local read, content = pcall(handle.readAll)
  pcall(handle.close)
  if not read then return nil, "invalid" end
  return content or ""
end

local function validIds(ids)
  if type(ids) ~= "table" then return nil end
  local n = #ids
  local count = 0
  for _ in pairs(ids) do count = count + 1 end
  if count ~= n or n > M.MAX_IDS then return nil end
  local seen, out = {}, {}
  for i = 1, n do
    local id = ids[i]
    if type(id) ~= "number" or id ~= math.floor(id) or id < 0 or id >= 2 ^ 31 or seen[id] then return nil end
    seen[id] = true
    out[i] = id
  end
  return out
end

-- ids, or nil, "missing" | "invalid" | "newer"
local function readFile(path)
  local content, reason = readContent(path)
  if not content then return nil, reason end
  local decoded, data = pcall(textutils.unserialize, content)
  if not decoded or type(data) ~= "table" or type(data.v) ~= "number" then return nil, "invalid" end
  if data.v > M.V then return nil, "newer" end
  if data.v ~= M.V then return nil, "invalid" end
  local ids = validIds(data.ids)
  if not ids then return nil, "invalid" end
  return ids
end

local function deleteFile(path)
  if fs.exists(path) and not fs.isDir(path) then fs.delete(path) end
end

function M.load(path)
  local self = setmetatable({ path = path, ids = {}, locked = false }, Trust)
  local ids, reason = readFile(path)
  if not ids and reason ~= "newer" then
    -- A crash between the .bak move and the .tmp install leaves only the .bak: use it when the primary
    -- is damaged or missing. Stay quiet when both are missing.
    local backup, backupReason = readFile(path .. ".bak")
    if backup then
      ids, reason = backup, nil
    elseif backupReason == "newer" then
      reason = "newer"
    elseif reason == "missing" then
      reason = nil
    end
  end
  if ids then
    self.ids = ids
  elseif reason == "newer" then
    self.locked = true
    self.warning = "trust file is from a newer version"
  elseif reason == "invalid" then
    self.warning = "trust file is damaged: starting empty"
  end
  return self
end

function Trust:save()
  if self.locked then return false, "locked" end
  local path, temp, backup = self.path, self.path .. ".tmp", self.path .. ".bak"
  local content = textutils.serialize({ v = M.V, ids = self.ids })
  local opened, handle = pcall(fs.open, temp, "w")
  if not opened or not handle then return false, "cannot save" end
  local wrote = pcall(handle.write, content)
  local closed = pcall(handle.close)
  if not wrote or not closed or readContent(temp) ~= content then
    pcall(deleteFile, temp)
    return false, "cannot save"
  end
  local current = readFile(path)
  local installed = false
  local replaced = pcall(function()
    if current then
      deleteFile(backup)
      fs.move(path, backup)
    else
      -- A damaged primary goes away; a usable .bak stays as the only good copy until the new file is in.
      deleteFile(path)
    end
    fs.move(temp, path)
    installed = true
  end)
  if not replaced or readContent(path) ~= content then
    if installed then pcall(deleteFile, path) end
    pcall(deleteFile, temp)
    return false, "cannot save"
  end
  pcall(deleteFile, backup)
  return true
end

function Trust:has(id)
  for _, v in ipairs(self.ids) do
    if v == id then return true end
  end
  return false
end

function Trust:list()
  local out = {}
  for i, v in ipairs(self.ids) do out[i] = v end
  return out
end

-- Applies a change and saves; a failed save restores the list.
function Trust:change(ids)
  if self.locked then return false, "locked" end
  local old = self.ids
  self.ids = ids
  local ok, reason = self:save()
  if not ok then
    self.ids = old
    return false, reason
  end
  return true
end

function Trust:add(id)
  if self.locked then return false, "locked" end
  if type(id) ~= "number" or id ~= math.floor(id) or id < 0 or id >= 2 ^ 31 then return false, "bad id" end
  if self:has(id) then return true end
  if #self.ids >= M.MAX_IDS then return false, "full" end
  local ids = self:list()
  ids[#ids + 1] = id
  return self:change(ids)
end

function Trust:remove(id)
  if not self:has(id) then return true end
  local ids = {}
  for _, v in ipairs(self.ids) do
    if v ~= id then ids[#ids + 1] = v end
  end
  return self:change(ids)
end

function Trust:clear()
  return self:change({})
end

return M
