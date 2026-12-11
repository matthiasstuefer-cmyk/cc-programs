-- turtle_lib.automata: read-only identification of an Advanced Peripherals automata core on one of the two
-- upgrade sides of a turtle. It looks at the peripheral's types and its method list and nothing else: it never
-- wraps, calls a method, moves or writes, and it holds no policy (which family may do what, which radius or rate
-- counts as qualified, whether the methods are enough is the caller's to decide).
--
--   detect(peripheral, side) -> CoreInfo | nil
--     peripheral = the CC peripheral API (getType, getMethods); side = "left" | "right" (any other side is nil)
--     CoreInfo = { side, type, family, methods }
--       type = the PRIMARY type string, the first one getType lists (a recognised type listed after another primary
--         is never taken for it); it keeps "overpowered_" where there is one: the variants are one family
--         with another tier, and the caller tells them apart by this string)
--       family = "weak" | "husbandry" | "end" for the six known core types, "other" for any other automata type
--         (one named "automata" or ending in "_automata"), whatever its methods say
--       methods = Set<string>, the method names the peripheral lists; empty while they are hidden (a core can show
--         its type before its first turn and no methods yet), and bounded
--     nil when nothing attached on that side is an automata core, or when the peripheral API cannot answer.
-- A server-disabled core keeps its primary type and lists its methods plus "peripheralDisabled": it is a core here, and
-- methods.peripheralDisabled tells the caller (the policy is the caller's) that it answers nothing.
-- A peripheral that throws, answers a wrong type or lists junk never makes detect throw: the answer is nil, or a
-- core with fewer methods. CC's termination is the one error passed through.
local stream = require("turtle_lib.state_stream")

local M = {}

M.SIDES = { left = true, right = true }
M.MAX_METHODS = 256 -- names kept from getMethods
M.MAX_NAME = 64 -- a type or method name longer than this is junk

local FAMILIES = { weak_automata = "weak", husbandry_automata = "husbandry", end_automata = "end" }

local function usable(name)
  return type(name) == "string" and #name >= 1 and #name <= M.MAX_NAME
end

-- family of one type string: a known one, "other" for any other automata type, nil for no automata type
local function familyOf(typeName)
  local known = FAMILIES[(typeName:gsub("^overpowered_", ""))]
  if known then return known end
  if typeName == "automata" or typeName:sub(-9) == "_automata" then return "other" end
end

-- Calls f(...) in a protected call; the termination passes through, any other error is no answer.
local function guarded(f, ...)
  local out = { pcall(f, ...) }
  if not out[1] then
    if out[2] == stream.TERMINATED then error(out[2], 0) end
    return nil
  end
  return out
end

function M.detect(peripheral, side)
  if side ~= "left" and side ~= "right" then return nil end
  if type(peripheral) ~= "table" or type(peripheral.getType) ~= "function" or type(peripheral.getMethods) ~= "function" then
    return nil
  end
  local got = guarded(peripheral.getType, side)
  if not got then return nil end
  -- the PRIMARY type (the first one) decides what the peripheral is: a recognised type listed after another primary is
  -- a secondary one and never stands in for it
  local primary = got[2]
  if not usable(primary) then return nil end
  local family = familyOf(primary)
  if not family then return nil end
  local methods = {}
  local listed = guarded(peripheral.getMethods, side)
  local list = listed and listed[2]
  if type(list) == "table" then
    local kept = 0
    for i = 1, #list do
      if kept >= M.MAX_METHODS then break end
      if usable(list[i]) then
        if not methods[list[i]] then kept = kept + 1 end
        methods[list[i]] = true
      end
    end
  end
  return { side = side, type = primary, family = family, methods = methods }
end

return M
