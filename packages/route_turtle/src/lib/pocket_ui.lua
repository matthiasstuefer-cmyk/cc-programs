-- pocket_ui: a small keyboard-first widget set for pocket computers (no Basalt).
-- Every widget draws into the term it was given and clamps to term.getSize(), so it works
-- on a 26x20 pocket and any other size. Colour is used only when term.isColour() says so;
-- on a monochrome terminal no colour function is called at all.
--
-- Input: widgets read events from opts.pullEvent (default os.pullEvent). Printable keys
-- act on "char" events, other keys (arrows, Enter, Tab, Backspace) on "key" events, so one
-- key press never acts twice. Tab cancels a prompt or menu. The event M.REDRAW makes a
-- waiting widget redraw itself (a program can show something else in between). Advanced
-- pockets may also click menu rows.
-- Generic: requires nothing from the route modules.
local M = {}

M.REDRAW = "pocket_ui_redraw"
-- Longest text a prompt accepts.
M.MAX_INPUT = 256

-- Text with control characters replaced, so a stray newline never breaks a row.
local function clean(s)
  return (tostring(s == nil and "" or s):gsub("%c", "?"))
end

function M.clamp(s, w)
  return clean(s):sub(1, math.max(0, w))
end

-- Lines of at most w characters, broken at spaces where possible; "\n" starts a new line.
function M.wrap(text, w)
  local out = {}
  w = math.max(1, w)
  for para in (tostring(text == nil and "" or text) .. "\n"):gmatch("([^\n]*)\n") do
    local line = ""
    for word in clean(para):gmatch("%S+") do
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
  while #out > 1 and out[#out] == "" do
    out[#out] = nil
  end
  return out
end

local UI = {}
UI.__index = UI

-- opts: pullEvent (an event source returning os.pullEvent-shaped values).
function M.new(t, opts)
  opts = opts or {}
  local colour = false
  if type(t.isColour) == "function" then
    colour = t.isColour() == true
  elseif type(t.isColor) == "function" then
    colour = t.isColor() == true
  end
  return setmetatable({
    t = t,
    colour = colour,
    pull = opts.pullEvent or function(...)
      return os.pullEvent(...)
    end,
  }, UI)
end

function UI:size()
  return self.t.getSize()
end

-- First and last body row (between header and footer).
function UI:body()
  local _, h = self:size()
  return 2, math.max(2, h - 1)
end

function UI:setColours(fg, bg)
  if not self.colour then
    return
  end
  self.t.setTextColour(fg or colours.white)
  self.t.setBackgroundColour(bg or colours.black)
end

-- Writes one full-width row (padded, clamped) at y.
function UI:text(y, s, fg, bg)
  local w, h = self:size()
  if y < 1 or y > h then
    return
  end
  local line = M.clamp(s, w)
  self:setColours(fg, bg)
  self.t.setCursorPos(1, y)
  self.t.write(line .. string.rep(" ", w - #line))
  self:setColours()
end

function UI:clear()
  self:setColours()
  self.t.clear()
  self.t.setCursorPos(1, 1)
end

function UI:header(s)
  self:text(1, s, colours.black, colours.yellow)
end

function UI:footer(s)
  local _, h = self:size()
  self:text(h, s, colours.lightGrey, colours.grey)
end

-- Wrapped lines from row y (default the first body row); returns the next free row.
-- colour: text colour on colour terminals.
function UI:message(lines, colour, y)
  local w = self:size()
  local _, last = self:body()
  y = y or 2
  if type(lines) ~= "table" then
    lines = { lines }
  end
  for _, s in ipairs(lines) do
    for _, part in ipairs(M.wrap(s, w)) do
      if y > last then
        return y
      end
      self:text(y, part, colour)
      y = y + 1
    end
  end
  return y
end

-- Draws items (strings) in the body, from row firstRow (default the first body row), with
-- "> " on the selected one, scrolled so the selection shows. Returns the top index used
-- (pass it back next time).
function UI:list(items, selected, top, firstRow)
  local first, last = self:body()
  first = math.max(first, math.min(firstRow or first, last))
  local rows = last - first + 1
  top = math.max(1, top or 1)
  selected = selected or 0
  if selected > 0 then
    if selected < top then
      top = selected
    elseif selected > top + rows - 1 then
      top = selected - rows + 1
    end
  end
  for r = 0, rows - 1 do
    local i = top + r
    local item = items[i]
    if item == nil then
      self:text(first + r, "")
    elseif i == selected then
      self:text(first + r, "> " .. clean(item), colours.black, colours.white)
    else
      self:text(first + r, "  " .. clean(item))
    end
  end
  return top, first, rows
end

-- Reads a line. validate(text) returns true, or false/nil and a hint shown under the
-- input. Returns the text, or nil when the player presses Tab.
function UI:prompt(label, validate, default)
  local text, hint = default and clean(default) or "", nil
  while true do
    local w = self:size()
    self:clear()
    self:header("Input")
    local y = self:message({ label }, nil, 2)
    local shown = "> " .. text
    if #shown > w - 1 then
      shown = "> " .. text:sub(-(w - 3))
    end
    self:text(y, shown)
    if hint then
      self:message({ hint }, colours.red, y + 1)
    end
    self:footer("Enter ok  Tab cancel")
    self.t.setCursorPos(math.min(#shown + 1, w), y)
    self.t.setCursorBlink(true)
    local ev, p1 = self.pull()
    self.t.setCursorBlink(false)
    if ev == "char" or ev == "paste" then
      text = (text .. clean(p1)):sub(1, M.MAX_INPUT)
    elseif ev == "key" and p1 == keys.backspace then
      text = text:sub(1, -2)
    elseif ev == "key" and p1 == keys.tab then
      return nil
    elseif ev == "key" and (p1 == keys.enter or p1 == keys.numPadEnter) then
      local ok, why = true, nil
      if validate then
        ok, why = validate(text)
      end
      if ok then
        return text
      end
      hint = why or "Not valid."
    end
  end
end

-- A list to pick from. Returns the index, or nil on Tab. opts: selected, footer, lines
-- (text shown above the list, taking body rows), hotkeys = { [char] = true } (returns
-- index, char), digits = false (no 1-9 shortcuts).
function UI:menu(title, items, opts)
  opts = opts or {}
  local sel, top = math.max(1, math.min(opts.selected or 1, #items)), 1
  while true do
    self:clear()
    self:header(title)
    local listTop, rows = opts.lines and self:message(opts.lines, nil, 2) or 2, nil
    top, listTop, rows = self:list(items, sel, top, listTop)
    self:footer(opts.footer or "Enter pick  Tab back")
    local ev, p1, _, p3 = self.pull()
    if ev == "key" then
      if p1 == keys.up then
        sel = sel > 1 and sel - 1 or math.max(1, #items)
      elseif p1 == keys.down then
        sel = sel < #items and sel + 1 or 1
      elseif p1 == keys.pageUp then
        sel = math.max(1, sel - rows)
      elseif p1 == keys.pageDown then
        sel = math.max(1, math.min(#items, sel + rows))
      elseif p1 == keys.home then
        sel = 1
      elseif p1 == keys["end"] then
        sel = math.max(1, #items)
      elseif (p1 == keys.enter or p1 == keys.numPadEnter) and #items > 0 then
        return sel
      elseif p1 == keys.tab then
        return nil
      end
    elseif ev == "char" then
      local ch = tostring(p1):lower()
      local n = tonumber(ch)
      if opts.hotkeys and opts.hotkeys[ch] then
        return (#items > 0 and sel or nil), ch
      elseif opts.digits ~= false and n and n >= 1 and items[n] then
        return n
      end
    elseif ev == "mouse_click" and type(p3) == "number" then
      local i = top + p3 - listTop
      if p3 >= listTop and items[i] then
        return i
      end
    end
  end
end

-- Long text to read: lines wrapped to the width in a list the player scrolls with the
-- arrows (Tab leaves).
function UI:scroll(title, lines)
  local w = self:size()
  local items = {}
  for _, line in ipairs(lines) do
    for _, part in ipairs(M.wrap(line, w - 2)) do
      items[#items + 1] = part
    end
  end
  local i = 1
  repeat
    i = self:menu(title, items, { selected = i, digits = false, footer = "Arrows scroll  Tab back" })
  until not i
end

-- Yes/no question: Y or Enter on "Yes" is true; N or Tab is false.
function UI:confirm(question)
  local i, ch = self:menu("Confirm", { "No", "Yes" }, { lines = { question }, hotkeys = { y = true, n = true },
    digits = false })
  if ch then
    return ch == "y"
  end
  return i == 2
end

-- Shows lines until the player presses Enter, Tab or a printable key. A printable key
-- ends it on its "char" event, so that character never reaches the next widget.
function UI:notice(title, lines, colour)
  while true do
    self:clear()
    self:header(title)
    self:message(lines, colour, 2)
    self:footer("Enter: continue")
    local ev, p1 = self.pull()
    if ev == "char" or ev == "mouse_click" or (ev == "key" and (p1 == keys.enter or p1 == keys.numPadEnter
      or p1 == keys.tab)) then
      return
    end
  end
end

return M
