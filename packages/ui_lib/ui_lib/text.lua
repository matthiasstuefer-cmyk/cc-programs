-- ui_lib.text: pure text helpers: cleaning, clipping, wrapping and the number, duration and clock formats.
local M = {}

local style = require("ui_lib.style")

-- The glyph bytes (style.glyph: arrows, dot, block) are characters, not control codes: they stay.
local KEEP = {}
for _, g in pairs(style.glyph) do
  KEEP[g] = true
end

local function replaceControl(c)
  if not KEEP[c] then
    return "?"
  end
end

-- Text with control characters (bytes 0-31) replaced, so a stray newline never breaks a row, except
-- the glyph bytes. Byte 127 and the CC font's upper bytes stay. nil is "". "%z" is the Lua 5.1 form of
-- "\0" in a pattern.
function M.clean(s)
  return (tostring(s == nil and "" or s):gsub("[%z\1-\31]", replaceControl))
end

-- Cleaned text of at most w characters; a cut ends in "~".
function M.clip(s, w)
  s = M.clean(s)
  if w <= 0 then
    return ""
  end
  if #s <= w then
    return s
  end
  if w == 1 then
    return "~"
  end
  return s:sub(1, w - 1) .. "~"
end

-- Lines of at most w characters, broken at spaces where possible; "\n" starts a new line.
function M.wrap(text, w)
  local out = {}
  w = math.max(1, w)
  for para in (tostring(text == nil and "" or text) .. "\n"):gmatch("([^\n]*)\n") do
    local line = ""
    for word in M.clean(para):gmatch("%S+") do
      while #word > w do
        if #line > 0 then
          out[#out + 1] = line
          line = ""
        end
        out[#out + 1] = word:sub(1, w)
        word = word:sub(w + 1)
      end
      if #line == 0 then
        line = word
      elseif #line + 1 + #word <= w then
        line = line .. " " .. word
      else
        out[#out + 1] = line
        line = word
      end
    end
    out[#out + 1] = line
  end
  return out
end

-- Display name, else the item id without namespace or storage variant suffix.
function M.prettyName(id, display)
  if type(display) == "string" and display ~= "" then
    return M.clean(display)
  end
  local name = M.clean(id):gsub("@.*$", ""):gsub("^[^:]*:", ""):gsub("_", " ")
  return (name:gsub("^%l", string.upper))
end

-- Plain up to 9999, then 12.3k and 4.5M. Truncates, never rounds up; one decimal below 100 of the unit.
function M.number(n)
  n = math.floor(tonumber(n) or 0)
  if n < 0 then
    return "-" .. M.number(-n)
  end
  if n <= 9999 then
    return string.format("%d", n)
  end
  local unit, div = "k", 1000
  if n >= 1000000 then
    unit, div = "M", 1000000
  end
  if n < 100 * div then
    return string.format("%d.%d%s", math.floor(n / div), math.floor(n / (div / 10)) % 10, unit)
  end
  return string.format("%d%s", math.floor(n / div), unit)
end

-- 45s, 3m 12s, 2h 05m.
function M.duration(secs)
  secs = math.max(0, math.floor(tonumber(secs) or 0))
  if secs < 60 then
    return string.format("%ds", secs)
  end
  if secs < 3600 then
    return string.format("%dm %ds", math.floor(secs / 60), secs % 60)
  end
  return string.format("%dh %02dm", math.floor(secs / 3600), math.floor(secs % 3600 / 60))
end

-- HH:MM from in-game hours (os.time() by default). Rounds the minutes, since textutils.formatTime
-- floors them and so drifts.
function M.clock(time)
  time = time or os.time()
  local h = math.floor(time)
  local m = math.min(59, math.floor((time - h) * 60 + 0.5))
  return string.format("%02d:%02d", h, m)
end

return M
