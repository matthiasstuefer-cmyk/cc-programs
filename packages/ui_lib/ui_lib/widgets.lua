-- ui_lib.widgets: interactive, blocking widgets for pocket computers and terminals (route_turtle's
-- pocket_ui in the design language). They draw into the term they are given, clamp to its size and pull
-- their own events, so they are not the board. Colour goes through ui_lib.style only: a monochrome
-- terminal gets no colour call at all.
--
-- Input: events come from opts.pullEvent (default os.pullEvent). Printable keys act on "char" events
-- (matched case-insensitively, so Caps Lock is harmless); other keys (arrows, Enter, Tab, Backspace)
-- act on "key" events, so one key press never acts twice. Tab goes back or cancels. M.REDRAW makes a
-- waiting widget redraw (a program can show something else in between). Advanced pockets may click
-- menu and list rows.
local style = require("ui_lib.style")
local text = require("ui_lib.text")
local draw = require("ui_lib.draw")

local M = {}

M.REDRAW = "ui_lib_redraw"
-- Longest text a prompt accepts.
M.MAX_INPUT = 256

local EMPTY = "Nothing here yet."

local glyph = style.glyph

local function isEnter(k)
  return k == keys.enter or k == keys.numPadEnter
end

local UI = {}
UI.__index = UI

-- opts: pullEvent (an event source returning os.pullEvent-shaped values).
function M.new(t, opts)
  opts = opts or {}
  return setmetatable({
    t = t,
    colour = style.isColour(t),
    pull = opts.pullEvent or function(...)
      return os.pullEvent(...)
    end,
  }, UI)
end

function UI:size()
  return self.t.getSize()
end

-- First and last body row (between the title bar and the footer).
function UI:body()
  local _, h = self:size()
  return 2, math.max(2, h - 1)
end

-- One full-width row at y, clipped with "~" and padded, in the role (default text).
function UI:text(y, s, role)
  local _, h = self:size()
  if y < 1 or y > h then
    return
  end
  draw.row(self.t, y, s, role or "text")
end

function UI:clear()
  if self.colour then
    style.apply(self.t, "text", style.BG)
  end
  self.t.clear()
  self.t.setCursorPos(1, 1)
end

-- The title bar; state is ok (default), busy, wait, error or off.
function UI:header(title, state)
  draw.title(self.t, title, state or "ok")
end

-- The footer: what the keys do, at the right end.
function UI:footer(s)
  draw.footer(self.t, "", s)
end

-- Wrapped lines from row y (default the first body row) in the role; returns the next free row. On a
-- monochrome terminal a bad line starts with the bad mark.
function UI:message(lines, role, y)
  local w = self:size()
  local _, last = self:body()
  y = y or 2
  if type(lines) ~= "table" then
    lines = { lines }
  end
  local mark = (role == "bad" and not self.colour) and style.MARK.bad or ""
  for _, s in ipairs(lines) do
    for _, part in ipairs(text.wrap(mark .. (s == nil and "" or tostring(s)), w)) do
      if y > last then
        return y
      end
      self:text(y, part, role)
      y = y + 1
    end
  end
  return y
end

-- The marker in front of the selected row: the right-arrow glyph on select colours, "* " on mono.
local function marker(colour)
  if colour then
    return glyph.right .. " "
  end
  return style.MARK.select
end

-- Draws items (strings) in the body, from row firstRow (default the first body row), the selected one
-- marked and scrolled into view. An empty list shows the sentence `empty` (default "Nothing here
-- yet."). Returns the top index used (pass it back next time), the first row and the row count.
function UI:list(items, selected, top, firstRow, empty)
  local first, last = self:body()
  first = math.max(first, math.min(firstRow or first, last))
  local rows = last - first + 1
  top = math.max(1, top or 1)
  selected = selected or 0
  if #items == 0 then
    for r = 0, rows - 1 do
      self:text(first + r, "")
    end
    self:message(empty or EMPTY, "hint", first)
    return 1, first, rows
  end
  if selected > 0 then
    if selected < top then
      top = selected
    elseif selected > top + rows - 1 then
      top = selected - rows + 1
    end
  end
  local mark = marker(self.colour)
  for r = 0, rows - 1 do
    local i = top + r
    local item = items[i]
    if item == nil then
      self:text(first + r, "")
    elseif i == selected then
      self:text(first + r, mark .. text.clean(item), "select")
    else
      self:text(first + r, "  " .. text.clean(item))
    end
  end
  return top, first, rows
end

-- cfg: title, lines (shown above the input), validate, default, footer, maxLength. Returns the text, or nil on Tab
-- (then the second result is what had been typed, for steps that keep it).
local function readLine(self, cfg)
  local value, hint = cfg.default and text.clean(cfg.default) or "", nil
  local limit = cfg.maxLength or M.MAX_INPUT
  local overflow = false
  local _, last = self:body()
  while true do
    local w = self:size()
    self:clear()
    self:header(cfg.title)
    local y = math.min(self:message(cfg.lines, nil, 2), last)
    local shown = "> " .. value
    if #shown > w - 1 then
      shown = "> " .. value:sub(-(w - 3))
    end
    self:text(y, shown)
    if hint then
      self:message({ hint }, "bad", y + 1)
    end
    self:footer(cfg.footer)
    self.t.setCursorPos(math.min(#shown + 1, w), y)
    self.t.setCursorBlink(true)
    local ev, p1 = self.pull()
    self.t.setCursorBlink(false)
    if ev == "char" or ev == "paste" then
      local input = text.clean(p1)
      if cfg.maxLength and #value + #input > limit then
        overflow, hint = true, ("Max %d bytes. Input rejected."):format(limit)
      else
        value = (value .. input):sub(1, limit)
        if overflow then overflow, hint = false, nil end
      end
    elseif ev == "key" and p1 == keys.backspace then
      value = value:sub(1, -2)
      if overflow then overflow, hint = false, nil end
    elseif ev == "key" and p1 == keys.tab then
      return nil, value
    elseif ev == "key" and isEnter(p1) and not overflow then
      local ok, why = true, nil
      if cfg.maxLength and #value > limit then
        ok, why = false, ("Max %d bytes."):format(limit)
      elseif cfg.validate then
        ok, why = cfg.validate(value)
      end
      if ok then
        return value
      end
      hint = why or "Not valid."
    end
  end
end

-- Reads a line. validate(text) returns true, or false/nil and a hint shown under the input. Returns the
-- text, or nil when the player presses Tab.
function UI:prompt(label, validate, default)
  return readLine(self, {
    title = "Input",
    lines = { label },
    validate = validate,
    default = default,
    footer = "Enter ok  Tab cancel",
  })
end

-- A list to pick from. Returns the index, or nil on Tab. opts: selected, footer, lines (text shown above
-- the list, taking body rows), hotkeys = { [char] = true } (lower case; returns index, char), digits =
-- false (no 1-9 shortcuts), empty (the sentence for an empty list).
function UI:menu(title, items, opts)
  opts = opts or {}
  local sel, top = math.max(1, math.min(opts.selected or 1, #items)), 1
  while true do
    self:clear()
    self:header(title)
    local listTop, rows = opts.lines and self:message(opts.lines, nil, 2) or 2, nil
    top, listTop, rows = self:list(items, sel, top, listTop, opts.empty)
    local footer = opts.footer
    if not footer then
      footer = #items > 0 and "Enter pick  Tab back" or "Tab back"
    end
    self:footer(footer)
    local ev, p1, p2, p3 = self.pull()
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
      elseif isEnter(p1) and #items > 0 then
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
    elseif ev == "mouse_click" and type(p3) == "number" and type(p2) == "number" then
      local i = top + p3 - listTop
      if p3 >= listTop and items[i] then
        return i
      end
    end
  end
end

-- Long text to read: lines wrapped to the width in a list the player scrolls with the arrows (Tab
-- leaves).
function UI:scroll(title, lines)
  local w = self:size()
  local items = {}
  for _, line in ipairs(lines) do
    for _, part in ipairs(text.wrap(line, w - 2)) do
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

-- Shows lines until the player presses Enter, Tab or a printable key. A printable key ends it on its
-- "char" event, so that character never reaches the next widget. A bad notice gets an error title bar.
function UI:notice(title, lines, role)
  while true do
    self:clear()
    self:header(title, role == "bad" and "error" or "ok")
    self:message(lines, role, 2)
    self:footer("Enter: continue")
    local ev, p1 = self.pull()
    if ev == "char" or ev == "mouse_click" or (ev == "key" and (isEnter(p1) or p1 == keys.tab)) then
      return
    end
  end
end

local function indexOf(list, value)
  for i, v in ipairs(list) do
    if v == value then
      return i
    end
  end
  return nil
end

-- Setup in numbered steps. list[i] = { text, prompt = { validate, default, maxLength } } (a typed answer) or
-- { text, choices = { ... } } (a pick). Each step says "Step i of n"; Enter accepts, Tab goes back one
-- step, keeping what was typed or picked (on step 1 it cancels). Returns the answers, in order, only after the last
-- step; nil when cancelled.
-- An explicit maxLength is a byte limit. Overflow rejects the whole edit and blocks Enter until the input is edited.
function UI:steps(title, list)
  local n = #list
  for i, step in ipairs(list) do
    if type(step.prompt) ~= "table" and type(step.choices) ~= "table" then
      error("step " .. i .. " needs a prompt or choices", 2)
    end
  end
  local answers = {}
  local i = 1
  while i <= n do
    local step = list[i]
    local lines = { string.format("Step %d of %d", i, n), step[1] or step.text or "" }
    local back = i > 1 and "Tab back" or "Tab cancel"
    local answer, draft
    if step.choices then
      local picked = self:menu(title, step.choices, {
        lines = lines,
        selected = indexOf(step.choices, answers[i]) or 1,
        footer = "Enter pick  " .. back,
      })
      answer = picked and step.choices[picked] or nil
    else
      local default = answers[i]
      if default == nil then
        default = step.prompt.default
      end
      answer, draft = readLine(self, {
        title = title,
        lines = lines,
        validate = step.prompt.validate,
        default = default,
        maxLength = step.prompt.maxLength,
        footer = "Enter ok  " .. back,
      })
    end
    if answer == nil then
      if i == 1 then
        return nil
      end
      if draft ~= nil then
        answers[i] = draft
      end
      i = i - 1
    else
      answers[i] = answer
      i = i + 1
    end
  end
  return answers
end

return M
