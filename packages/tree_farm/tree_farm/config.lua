-- tree_farm config: /tree_farm.cfg, a Lua table literal read with textutils.unserialize.
-- Spec "Commands": size, plane, pollSeconds, saplingMin, saplingFull, saplingKeep, deliver, extraSpecies.
-- (saplingMin2x2 is the 2x2 reserve minimum, spec builder's call 6.)
local M = {}

local DEFAULTS = {
  size = 1,
  plane = "right",
  pollSeconds = 30,
  saplingMin = 3,
  saplingFull = 5,
  saplingKeep = 16,
  saplingMin2x2 = 4,
  deliver = "logs",
  extraSpecies = {},
}

-- A fresh copy of the defaults (the one source: load, write_defaults and the status command use it).
local function copyDefaults()
  local cfg = {}
  for k, v in pairs(DEFAULTS) do
    cfg[k] = v
  end
  cfg.extraSpecies = {}
  return cfg
end

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function isCount(v)
  return finite(v) and v == math.floor(v) and v >= 0
end

-- Each checker returns nil when the value is fine, else the reason.
local CHECKS = {
  size = function(v)
    if v ~= 1 and v ~= 2 then
      return "must be 1 or 2"
    end
  end,
  plane = function(v)
    if v ~= "right" and v ~= "left" then
      return 'must be "right" or "left"'
    end
  end,
  pollSeconds = function(v)
    if not finite(v) or v < 5 then
      return "must be a number of at least 5"
    end
  end,
  saplingMin = function(v)
    if not isCount(v) then
      return "must be a whole number, 0 or more"
    end
  end,
  saplingFull = function(v)
    if not isCount(v) then
      return "must be a whole number, 0 or more"
    end
  end,
  saplingKeep = function(v)
    if not isCount(v) then
      return "must be a whole number, 0 or more"
    end
  end,
  saplingMin2x2 = function(v)
    if not isCount(v) then
      return "must be a whole number, 0 or more"
    end
  end,
  deliver = function(v)
    if v ~= "logs" and v ~= "charcoal" then
      return require("tree_farm.status").MESSAGES.deliver_invalid
    end
  end,
  extraSpecies = function(v)
    if type(v) ~= "table" then
      return "must be a table (species definitions are checked by species.extend)"
    end
  end,
}

-- Order of checks, so the error is the same every run.
local ORDER = { "size", "plane", "pollSeconds", "saplingMin", "saplingFull", "saplingKeep", "saplingMin2x2", "deliver", "extraSpecies" }

function M.defaults()
  return copyDefaults()
end

local function readFile(path)
  local h = fs.open(path, "r")
  if not h then
    return nil
  end
  local text = h.readAll()
  h.close()
  return text
end

-- Missing file gives the defaults. Returns cfg, or nil and "<key>: <why>".
function M.load(path)
  local cfg = copyDefaults()
  if not fs.exists(path) then
    return cfg
  end
  local text = readFile(path)
  if not text then
    return nil, "config: cannot read " .. path
  end
  local data = textutils.unserialize(text)
  if data == nil then
    return nil, "config: " .. path .. " does not parse as a Lua table"
  end
  if type(data) ~= "table" then
    return nil, "config: " .. path .. " must be a table, got " .. type(data)
  end
  local unknown = {}
  for k in pairs(data) do
    if not CHECKS[k] then
      unknown[#unknown + 1] = tostring(k)
    end
  end
  if #unknown > 0 then
    table.sort(unknown)
    return nil, unknown[1] .. ": unknown key"
  end
  for _, k in ipairs(ORDER) do
    if data[k] ~= nil then
      local why = CHECKS[k](data[k])
      if why then
        return nil, k .. ": " .. why
      end
      cfg[k] = data[k]
    end
  end
  if cfg.size == 2 and cfg.saplingKeep < cfg.saplingMin2x2 then
    return nil, "saplingKeep: must be at least saplingMin2x2 (" .. cfg.saplingMin2x2 .. ") for size 2"
  end
  if cfg.saplingKeep < cfg.saplingFull then
    return nil, "saplingKeep: must be at least saplingFull (" .. cfg.saplingFull .. ")"
  end
  if cfg.saplingFull < cfg.saplingMin then
    return nil, "saplingFull: must be at least saplingMin (" .. cfg.saplingMin .. ")"
  end
  return cfg
end

-- Writes the defaults file only when there is none. Returns true when it wrote.
function M.write_defaults(path)
  if fs.exists(path) then
    return false
  end
  local h = fs.open(path, "w")
  if not h then
    return false, "config: cannot write " .. path
  end
  h.write(textutils.serialize(copyDefaults()))
  h.close()
  return true
end

return M
