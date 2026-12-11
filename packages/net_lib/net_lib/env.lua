-- Shared ComputerCraft defaults for presence and watch. CC Lua 5.1.
local M = {}

local TIMER_GRACE = 1 -- allow queued events a little time to reach the handler

function M.new(overrides)
  local env = {
    rednet = rednet, peripheral = peripheral,
    epoch = function() return os.epoch("utc") end,
    clock = function() return os.epoch("utc") / 1000 end,
    queueEvent = os.queueEvent,
    startTimer = os.startTimer, cancelTimer = os.cancelTimer, pullEvent = os.pullEvent,
    sleep = sleep, random = math.random,
    label = function() return os.getComputerLabel() end,
    device = function()
      if turtle then return "turtle" end
      if pocket then return "pocket" end
      return "computer"
    end,
    readFile = function(path)
      if not fs.exists(path) then return nil end
      local h = fs.open(path, "r")
      if not h then return nil end
      local s = h.readAll()
      h.close()
      return s
    end,
  }
  for k, v in pairs(overrides or {}) do env[k] = v end
  return env
end

function M.timerOverdue(due, now)
  return now > due + TIMER_GRACE
end

return M
