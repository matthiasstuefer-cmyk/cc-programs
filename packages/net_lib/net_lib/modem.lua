-- net_lib.modem: opens rednet on attached modems. env (optional, for tests) = { rednet, peripheral }.
-- openAll(env, which) accepts "all" (default) or "wireless" (isWireless() returns true).
-- A modem without isWireless is treated as wired. Invalid selections raise.
-- CC Lua 5.1.

local M = {}

function M.checkSelection(which)
  if which == nil then return "all" end
  if which == "all" or which == "wireless" then return which end
  error('net_lib.modem: expected "all" or "wireless" for modems', 3)
end

local function defaults(env)
  env = env or {}
  return env.rednet or rednet, env.peripheral or peripheral
end

local function peripheralNames(p)
  if not p then return {} end
  local ok, names = pcall(p.getNames)
  if not ok or type(names) ~= "table" then return {} end
  return names
end

-- True when rednet has any modem open, including one opened by another part of the program.
function M.isOpen(env)
  local r = defaults(env)
  if not r then return false end
  local ok, open = pcall(r.isOpen)
  return ok and open == true
end

-- True when the peripheral on `side` is a modem. Never raises.
function M.isModem(env, side)
  local _, p = defaults(env)
  if type(side) ~= "string" or not p then return false end
  local ok, result
  if p.hasType then
    ok, result = pcall(p.hasType, side, "modem")
    if ok then return result == true end
  end
  ok, result = pcall(p.getType, side)
  if not ok then return false end
  return result == "modem"
end

-- Opens an attached modem matching the validated selection. True only when this call opened it.
function M.open(env, side, which)
  local r, p = defaults(env)
  if not r or not M.isModem(env, side) then return false end
  if which == "wireless" then
    local ok, wireless = pcall(p.call, side, "isWireless")
    if not ok or wireless ~= true then return false end
  end
  local ok, isOpen = pcall(r.isOpen, side)
  if ok and isOpen then return false end
  local opened = pcall(r.open, side)
  return opened
end

-- Returns how many matching modems this call opened.
function M.openAll(env, which)
  which = M.checkSelection(which)
  local r, p = defaults(env)
  if not r then return 0 end
  local count = 0
  for _, side in ipairs(peripheralNames(p)) do
    if M.open(env, side, which) then count = count + 1 end
  end
  return count
end

-- Set of attached modems open in rednet, including modems opened by another caller.
function M.openSides(env)
  local r, p = defaults(env)
  local sides = {}
  if not r then return sides end
  for _, side in ipairs(peripheralNames(p)) do
    if M.isModem(env, side) then
      local ok, open = pcall(r.isOpen, side)
      if ok and open == true then sides[side] = true end
    end
  end
  return sides
end

function M.hasNewSide(previous, current)
  for side in pairs(current) do
    if not previous[side] then return true end
  end
  return false
end

return M
