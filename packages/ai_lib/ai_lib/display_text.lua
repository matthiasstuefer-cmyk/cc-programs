local M = {}

local punctuation = {
  [0x00A0] = " ", [0x00D7] = "x",
  [0x2013] = "-", [0x2014] = "-",
  [0x2018] = "'", [0x2019] = "'", [0x201A] = "'", [0x201B] = "'",
  [0x201C] = '"', [0x201D] = '"', [0x201E] = '"', [0x201F] = '"',
  [0x2022] = "-", [0x2026] = "...", [0x2248] = "~",
}

local function decode(lead, tail)
  local width, point, minimum
  if lead >= 192 and lead < 224 then
    width, point, minimum = 2, lead - 192, 128
  elseif lead >= 224 and lead < 240 then
    width, point, minimum = 3, lead - 224, 2048
  elseif lead >= 240 and lead < 248 then
    width, point, minimum = 4, lead - 240, 65536
  else
    return nil, 0
  end
  for i = 1, width - 1 do
    local byte = tail:byte(i)
    if not byte then return nil, i - 1 end
    point = point * 64 + byte - 128
  end
  if point < minimum or point > 0x10FFFF or (point >= 0xD800 and point <= 0xDFFF) then
    return nil, width - 1
  end
  return point, width - 1
end

local function glyph(point)
  if not point then return "?" end
  if punctuation[point] then return punctuation[point] end
  if point >= 160 and point <= 255 then return string.char(point) end
  if point >= 0x2190 and point <= 0x21FF then return "->" end
  return "?"
end

local function replaceSequence(lead, tail)
  local point, consumed = decode(lead:byte(), tail)
  return glyph(point) .. ("?"):rep(#tail - consumed)
end

local function stripMarkdown(line)
  line = line:gsub("^ *#+ +", "")
  -- Save code spans while removing emphasis. The decoder has already replaced input NULs.
  local code = {}
  line = line:gsub("`([^`]+)`", function(inner)
    code[#code + 1] = inner
    return "\0"
  end)
  line = line:gsub("%*%*(.-)%*%*", "%1"):gsub("__(.-)__", "%1")
  local span = 0
  return (line:gsub("%z", function()
    span = span + 1
    return code[span]
  end))
end

function M.convert(value)
  -- The client validates the frame size first. Use native scans so progress can be
  -- converted without pulling events between WebSocket receives.
  return (value:gsub("\r\n", "\n"):gsub("\t", " "):gsub("[%z\1-\8\11-\31\127]", "?")
    :gsub("([\128-\255])([\128-\191]*)", replaceSequence):gsub("[^\n]+", stripMarkdown))
end

return M
