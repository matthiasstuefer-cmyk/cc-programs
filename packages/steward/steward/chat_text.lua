local text = require("ui_lib.text")

local M = {}

-- Answers and tool errors can mention item ids inline. Keep clock times and punctuation intact.
function M.lines(value)
  value = value:gsub("%f[%w_./-]([a-z0-9_.-]+:[a-z0-9_.-][a-z0-9_./-]*@?%x*)", function(id)
    if id:match("^%d+:%d+%.*$") then return id end
    local key, periods = id:match("^(.-)(%.*)$")
    return text.prettyName(key) .. periods
  end)
  local out = {}
  for line in (value .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
    if #out % 1024 == 0 then sleep(0) end
  end
  return out
end

function M.craftLines(value, uncertain)
  local out = M.lines(value)
  if uncertain then out[#out + 1] = "Craft may have started." end
  return out
end

-- Lines for a confirmed proposal's reply; only a craft adds its own "may have started" line.
function M.replyLines(value, uncertain, tool)
  if tool == nil or tool == "craft" then return M.craftLines(value, uncertain) end
  return M.lines(value)
end

-- A delivery result { moved, queued, text } as lines: the vault's own text carries the counts.
function M.moveLines(result, name)
  if result.text then return M.lines(result.text) end
  local line = ("Moved %d"):format(result.moved or 0)
  if name then line = line .. " " .. name end
  if result.queued then line = line .. ", and some is queued" end
  return M.lines(line)
end

function M.askError(reason)
  if reason == "busy" then return "Busy, try again in a moment" end
  if reason == "timeout" then return "AI offline. The request timed out." end
  if reason == "offline" then return "AI offline" end
  return "Ask failed: " .. (reason or "error")
end

return M
