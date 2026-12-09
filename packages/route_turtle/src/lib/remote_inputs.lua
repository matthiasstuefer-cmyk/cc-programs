-- Pocket remote, pure part: job input prompts from declarations, input declarations, and
-- where an item input's value comes from when a job is run. An item value may be a name,
-- { slot = n } (the turtle uses the item in its slot n when it accepts the job), or left
-- out when the declaration has a default slot; the turtle resolves slots and validates.
local compose = require("src.lib.remote_compose")
local route_util = require("src.lib.route_util")

local M = {}

local copy = route_util.copy
local isInt = route_util.isInt
local validItem = route_util.validItem

local function validSlot(n)
  return isInt(n) and n >= 1 and n <= route_util.SLOTS
end


local function validDecl(d)
  return type(d) == "table" and (d.type == "item" or d.type == "int")
end

-- Prompts for a job's declared inputs, sorted by name: { name, label, choices?, parse(text,
-- allowRefs) -> true, value | false, hint }. With allowRefs "$name" passes a caller input.
function M.inputPrompts(decls)
  local names = {}
  for name, d in pairs(type(decls) == "table" and decls or {}) do
    if type(name) == "string" and validDecl(d) then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  local out = {}
  for i, name in ipairs(names) do
    local d = decls[name]
    local p = { name = name, decl = d }
    if d.type == "int" then
      local lo, hi = isInt(d.min) and d.min or nil, isInt(d.max) and d.max or nil
      local f = { type = "int", min = lo, max = hi }
      p.label = name .. ((lo or hi) and (" (" .. (lo or "") .. "-" .. (hi or "") .. ")") or " (number)")
      p.parse = function(text, allowRefs)
        f.input = allowRefs
        return compose.parse(f, text)
      end
    else
      local allowed = {}
      for _, a in ipairs(type(d.allowed) == "table" and d.allowed or {}) do
        if validItem(a) then
          allowed[#allowed + 1] = a
        end
      end
      p.choices = #allowed > 0 and allowed or nil
      p.slot = validSlot(d.slot) and d.slot or nil
      p.label = name .. (p.slot and (" (slot " .. p.slot .. " default)") or p.choices and " (pick)" or " (item or #tag)")
      p.parse = function(text, allowRefs)
        local ok, v = compose.parse({ type = "item", input = allowRefs }, text)
        if ok and p.choices and type(v) == "string" then
          for _, a in ipairs(p.choices) do
            if a == v then
              return true, v
            end
          end
          return false, "Not in the allowed list."
        end
        return ok, v
      end
    end
    out[i] = p
  end
  return out
end

-- An input declaration from { type, min?, max?, allowed? }, or nil, reason.
function M.buildDecl(a)
  if type(a) ~= "table" then
    return nil, "no answers"
  end
  if a.type == "int" then
    if a.min ~= nil and a.max ~= nil and a.min > a.max then
      return nil, "Min is above max."
    end
    return { type = "int", min = a.min, max = a.max }
  elseif a.type == "item" then
    if a.slot ~= nil and not validSlot(a.slot) then
      return nil, "Slot 1 to " .. route_util.SLOTS .. "."
    end
    return { type = "item", allowed = a.allowed and copy(a.allowed) or nil, slot = a.slot }
  end
  return nil, "Type is item or int."
end

-- Where an item input's value can come from, in menu order: { label, kind } with kind
-- "default" (the declared slot), "type" (a name, or a pick from the allowed list), "slot"
-- (a turtle slot) or "inv" (an item in the turtle's inventory now). slots: offer slot
-- values (false when the value goes into a call inside another job).
function M.itemSources(p, slots)
  local out = {}
  if slots and p.slot then
    out[#out + 1] = { label = "Default: slot " .. p.slot, kind = "default" }
  end
  out[#out + 1] = { label = p.choices and "Pick an allowed item" or "Type a name", kind = "type" }
  if slots then
    out[#out + 1] = { label = "From a turtle slot", kind = "slot" }
  end
  out[#out + 1] = { label = "From the turtle's items", kind = "inv" }
  return out
end

-- The value for a source. arg: the typed text (type, slot), or { slot, name } picked from
-- the inventory (inv). Returns true, value (nil: leave it to the default slot), or false,
-- hint.
function M.sourceValue(p, kind, arg)
  if kind == "default" then
    return true, nil
  elseif kind == "type" then
    return p.parse(arg, false)
  elseif kind == "slot" then
    local n = tonumber(arg)
    if not validSlot(n) then
      return false, "Slot 1 to " .. route_util.SLOTS .. "."
    end
    return true, { slot = n }
  elseif kind == "inv" and type(arg) == "table" and validItem(arg.name) then
    return p.parse(arg.name, false)
  end
  return false, "Nothing picked."
end

-- The turtle's items from inv_get (untrusted), as a sorted list { slot, name, count, label }.
function M.invItems(slots)
  local out = {}
  for slot = 1, route_util.SLOTS do
    local s = type(slots) == "table" and slots[slot]
    if type(s) == "table" and validItem(s.name) then
      local n = isInt(s.count) and s.count or 0
      out[#out + 1] = { slot = slot, name = s.name, count = n, label = slot .. ": " .. compose.short(s.name) .. " x" .. n }
    end
  end
  return out
end

return M
