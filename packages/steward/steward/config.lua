local pocket = require("steward.pocket_proto")
local vaultProto = require("steward.vault_proto")

local M = { PATH = "/.steward.dat", V = 2, MAX_RELAY_URL = 2048, MAX_GAME_TOKEN = 2048 }
local TEMP, BACKUP = M.PATH .. ".tmp", M.PATH .. ".bak"
local MAX_FILE = 16384

local function word(s, limit)
  return type(s) == "string" and #s > 0 and #s <= limit and not s:find("[%s%c]")
end

local function relayAddress(value)
  if not word(value, M.MAX_RELAY_URL) then return end
  local scheme, authority = value:match("^(wss?)://([^/?#]+)")
  if not authority then return end
  -- Match the entire authority, with brackets around IPv6 and no userinfo.
  local host = authority:match("^([%w.%-]+)$") or authority:match("^([%w.%-]+):%d+$")
    or authority:match("^(%[[%x.]*:[%x:.]+%])$") or authority:match("^(%[[%x.]*:[%x:.]+%]):%d+$")
  if host then return scheme, host:lower() end
end

local function relayAllowed(scheme, host)
  return scheme == "wss" or (scheme == "ws" and (host == "localhost" or host == "127.0.0.1" or host == "[::1]"))
end

function M.isRelayUrl(value)
  return relayAllowed(relayAddress(value))
end

function M.isGameToken(value)
  return word(value, M.MAX_GAME_TOKEN)
end

local function validate(cfg, loading)
  if type(cfg) ~= "table" then return nil, "invalid config" end
  if type(cfg.v) == "number" and cfg.v > M.V then return nil, "newer" end
  -- v1 listed bare pocket ids; v2 lists { id, station } records. Both load as v2.
  if (cfg.v ~= M.V and cfg.v ~= 1) or (cfg.model ~= nil and not word(cfg.model, 64))
    or (cfg.vault ~= nil and not pocket.isComputerId(cfg.vault))
    or (cfg.pockets ~= nil and type(cfg.pockets) ~= "table") then
    return nil, "invalid config"
  end
  local url, token = cfg.url, cfg.token
  if url ~= nil or token ~= nil then
    local scheme, host = relayAddress(url)
    if not scheme or not M.isGameToken(token) then return nil, "invalid config" end
    if not relayAllowed(scheme, host) then
      if not loading then return nil, "invalid config" end
      -- Keep pairings from older setups whose remote relay used plaintext.
      url, token = nil, nil
    end
  end
  local pockets, seen, count, last = {}, {}, 0, 0
  for i, entry in pairs(cfg.pockets or {}) do
    local id, station = entry, nil
    if cfg.v ~= 1 then
      if type(entry) ~= "table" then return nil, "invalid config" end
      for field in pairs(entry) do
        if field ~= "id" and field ~= "station" then return nil, "invalid config" end
      end
      id, station = entry.id, entry.station
    end
    if not pocket.isComputerId(i) or i < 1 or i > pocket.MAX_POCKETS
      or not pocket.isComputerId(id) or seen[id]
      or (station ~= nil and not vaultProto.isStationId(station)) then return nil, "invalid config" end
    pockets[i], seen[id] = { id = id, station = station }, true
    count, last = count + 1, math.max(last, i)
  end
  if count ~= last then return nil, "invalid config" end
  return { v = M.V, url = url, token = token, vault = cfg.vault, pockets = pockets, model = cfg.model }
end

-- The ids of the paired pockets, in pairing order.
function M.pocketIds(cfg)
  local ids = {}
  for i, entry in ipairs(cfg.pockets or {}) do ids[i] = entry.id end
  return ids
end

-- The delivery station of a paired pocket (the vault station's numeric id), or nil.
function M.stationFor(cfg, pocketId)
  for _, entry in ipairs(cfg.pockets or {}) do
    if entry.id == pocketId then return entry.station end
  end
end

-- A copy of cfg.pockets with the pocket added, or its station replaced (nil clears it).
function M.pocketsWith(cfg, id, station)
  local out, found = {}, false
  for i, entry in ipairs(cfg.pockets or {}) do
    out[i] = { id = entry.id, station = entry.station }
    if entry.id == id then out[i].station, found = station, true end
  end
  if not found then out[#out + 1] = { id = id, station = station } end
  return out
end

local function readContent(path)
  if not fs.exists(path) then return nil, "missing" end
  if fs.isDir(path) or fs.getSize(path) > MAX_FILE then return nil, "invalid config" end
  local opened, handle = pcall(fs.open, path, "r")
  if not opened or not handle then return nil, "cannot read config" end
  local read, content = pcall(handle.readAll)
  local closed = pcall(handle.close)
  if not read or not closed then return nil, "cannot read config" end
  return content or ""
end

local function readConfig(path)
  local content, reason = readContent(path)
  if not content then return nil, reason end
  local decoded, data = pcall(textutils.unserialize, content)
  if not decoded then return nil, "invalid config" end
  return validate(data, true)
end

function M.load()
  local primary, reason = readConfig(M.PATH)
  if primary or reason == "newer" then return primary, reason end
  local backup, backupReason = readConfig(BACKUP)
  if backup or backupReason == "newer" or reason == "missing" then return backup, backupReason end
  return nil, reason
end

local function deleteFile(path)
  if fs.exists(path) and not fs.isDir(path) then fs.delete(path) end
end

function M.save(cfg)
  if type(cfg) ~= "table" then return false, "invalid config" end
  local data, reason = validate({
    v = (type(cfg.v) == "number" and cfg.v > M.V) and cfg.v or M.V, url = cfg.url, token = cfg.token,
    vault = cfg.vault, pockets = cfg.pockets, model = cfg.model,
  })
  if not data then return false, reason end
  local primary, primaryReason = readConfig(M.PATH)
  local _, backupReason = readConfig(BACKUP)
  if primaryReason == "newer" or backupReason == "newer" then return false, "newer" end

  local content = textutils.serialize(data)
  if #content > MAX_FILE then return false, "invalid config" end
  local handle = fs.open(TEMP, "w")
  if not handle then return false, "cannot write config" end
  local wrote = pcall(handle.write, content)
  local closed = pcall(handle.close)
  if not wrote or not closed or readContent(TEMP) ~= content then
    pcall(deleteFile, TEMP)
    return false, "cannot write config"
  end
  local installed = false
  local replaced = pcall(function()
    if primary then
      deleteFile(BACKUP)
      fs.move(M.PATH, BACKUP)
    else
      -- When the backup is the only usable copy, leave it in place.
      deleteFile(M.PATH)
    end
    fs.move(TEMP, M.PATH)
    installed = true
  end)
  if not replaced or readContent(M.PATH) ~= content then
    if installed then pcall(deleteFile, M.PATH) end
    pcall(deleteFile, TEMP)
    return false, "cannot replace config"
  end
  pcall(deleteFile, BACKUP)
  return true
end

return M
