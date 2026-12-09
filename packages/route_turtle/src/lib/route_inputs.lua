-- Route turtle job inputs from turtle slots (pure; requires only route_util, so
-- route_library can use it without a cycle). route_library re-exports resolveSlots.
local route_util = require("src.lib.route_util")

local M = {}
-- Most entries an item input's allowed list may hold.
M.MAX_ALLOWED = 64
-- Fields a declaration may have, per input type.
local DECL_KEYS = { item = { type = true, allowed = true, slot = true }, int = { type = true, min = true, max = true } }

local copy = route_util.copy
local isInt = route_util.isInt
local validItem = route_util.validItem

-- nil, or an error for one input declaration: { type = "item", allowed? = { names or
-- "#tags" }, slot? = 1..16 } or { type = "int", min?, max? } (integers, min <= max), with
-- no other fields. Declarations come from paired computers (lib_put): every field is
-- checked before anything compares against it.
function M.checkDecl(name, decl)
  if not route_util.validName(name) then
    return "input name " .. tostring(name) .. " must be 1 to " .. route_util.MAX_NAME .. " letters, digits, _ or -"
  end
  if type(decl) ~= "table" then
    return "input " .. name .. " has no declaration"
  end
  local keys = DECL_KEYS[decl.type]
  if not keys then
    return "input " .. name .. " must have type item or int"
  end
  for k in pairs(decl) do
    if not keys[k] then
      return "input " .. name .. " has unknown field " .. tostring(k)
    end
  end
  if decl.type == "item" then
    if decl.allowed ~= nil then
      if not route_util.isList(decl.allowed) or #decl.allowed == 0 or #decl.allowed > M.MAX_ALLOWED then
        return "input " .. name .. ": allowed must list 1 to " .. M.MAX_ALLOWED .. " items"
      end
      for _, a in ipairs(decl.allowed) do
        if not validItem(a) then
          return "input " .. name .. ": allowed entry " .. tostring(a) .. " is not an item name or #tag"
        end
      end
    end
    if decl.slot ~= nil and not (isInt(decl.slot) and decl.slot >= 1 and decl.slot <= route_util.SLOTS) then
      return "input " .. name .. " has a bad default slot"
    end
    return nil
  end
  for _, k in ipairs({ "min", "max" }) do
    if decl[k] ~= nil and not isInt(decl[k]) then
      return "input " .. name .. ": " .. k .. " must be an integer"
    end
  end
  if decl.min ~= nil and decl.max ~= nil and decl.min > decl.max then
    return "input " .. name .. ": min is above max"
  end
  return nil
end

-- Item inputs from turtle slots: a value { slot = n } means "the item in slot n when the
-- job is accepted"; a declaration's `slot = n` is used when no value is given. Returns a
-- copy of values with every such slot replaced by the item name detail(n) reports, or
-- nil, err. Pure: detail(slot) returns { name } or nil (the turtle's getItemDetail). The
-- resolved names are what prepare validates (allowed lists apply) and what job state keeps.
function M.resolveSlots(lib, jobName, values, detail)
  local job = type(lib) == "table" and type(lib.jobs) == "table" and type(jobName) == "string" and lib.jobs[jobName]
  if values ~= nil and type(values) ~= "table" then
    return nil, "inputs must be a table"
  end
  local out = copy(values or {})
  local decls = type(job) == "table" and type(job.inputs) == "table" and job.inputs or {}
  for name, decl in pairs(decls) do
    if type(name) == "string" and type(decl) == "table" and decl.type == "item" then
      local v = out[name]
      if v == nil and decl.slot ~= nil then
        v = { slot = decl.slot }
      end
      if type(v) == "table" then
        local n = v.slot
        if next(v, next(v)) ~= nil or not (isInt(n) and n >= 1 and n <= route_util.SLOTS) then
          return nil, "input " .. name .. ": slot must be 1 to " .. route_util.SLOTS
        end
        local d = detail(n)
        if type(d) ~= "table" or not validItem(d.name) then
          return nil, "input " .. name .. ": slot " .. n .. " is empty"
        end
        out[name] = d.name
      end
    end
  end
  return out
end

return M
