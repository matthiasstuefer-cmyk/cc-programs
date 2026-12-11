-- ui_lib.draw: low-level painting. Every function takes the target first, clamps to t.getSize(), writes
-- whole cells and leaves no stale text. It only paints: where things go is decided by layout. Colour
-- goes through ui_lib.style only, so a monochrome target never sees a colour call.
local style = require("ui_lib.style")
local text = require("ui_lib.text")
local teletext = require("ui_lib.teletext")

local M = {}

local glyph = style.glyph
local BG = style.BG

local STATE_ROLE = { running = "active", done = "good", stopped = "bad" }

local function pad(s, w)
  if #s >= w then
    return s
  end
  return s .. string.rep(" ", w - #s)
end

-- s clipped (with "~") and padded to exactly w columns; align "right" puts the text at the right.
local function fit(s, w, align)
  if w <= 0 then
    return ""
  end
  s = text.clip(s, w)
  if align == "right" then
    return string.rep(" ", w - #s) .. s
  end
  return pad(s, w)
end

-- Writes s at x, y, cut to the screen, in the role on bg (default black); fill: the role's colour as
-- background instead. Returns the width written.
local function put(t, x, y, s, role, bg, fill)
  local tw, th = t.getSize()
  if y < 1 or y > th then
    return 0
  end
  if x < 1 then
    s = s:sub(2 - x)
    x = 1
  end
  if x + #s - 1 > tw then
    s = s:sub(1, tw - x + 1)
  end
  if #s == 0 then
    return 0
  end
  t.setCursorPos(x, y)
  if fill then
    style.applyFill(t, role)
  else
    style.apply(t, role, bg or BG)
  end
  t.write(s)
  return #s
end

-- Columns x..x+w-1 of row y (defaults: the rest of the row) get s, clipped and padded, in the role.
function M.row(t, y, s, role, x, w)
  local tw = t.getSize()
  x = x or 1
  w = w or (tw - x + 1)
  if x < 1 then
    w = w + x - 1
    x = 1
  end
  w = math.min(w, tw - x + 1)
  if w <= 0 then
    return
  end
  put(t, x, y, fit(s, w), role or "text")
end

function M.title(t, title, state, action)
  local tw = t.getSize()
  local badge = style.badge(state)
  local label = text.clean(title)
  if action ~= nil then
    label = label .. " (" .. text.clean(action) .. ")"
  end
  local line
  if tw <= #badge then
    line = badge:sub(-tw)
  else
    line = fit(label, tw - #badge - 1) .. " " .. badge
  end
  t.setCursorPos(1, 1)
  style.applyState(t, state)
  t.write(line)
end

-- The right side (keys) stays whole; the left is clipped to what is left.
function M.footer(t, left, right)
  local tw, th = t.getSize()
  right = text.clean(right)
  local line
  if #right >= tw then
    line = fit(right, tw)
  else
    local area = tw - #right - 1
    line = fit(left, area) .. (area >= 0 and " " or "") .. right
    line = pad(line, tw)
  end
  put(t, 1, th, line, "hint")
end

-- A share of 0 or less leaves the column out: width 0, no gap.
local function hidden(c)
  return not c.width and (c.share or 1) <= 0
end

-- cols[i] = { name, width = n | share = n, align = "right"|nil } -> widths. Fixed widths first, the
-- shares split what is left, one space between columns.
function M.columns(cols, w)
  local fixed, shares, visible = 0, 0, 0
  for _, c in ipairs(cols) do
    if c.width then
      fixed = fixed + c.width
      visible = visible + 1
    elseif not hidden(c) then
      shares = shares + (c.share or 1)
      visible = visible + 1
    end
  end
  local left = math.max(0, w - fixed - math.max(0, visible - 1))
  local widths, usedShare, given = {}, 0, 0
  for i, c in ipairs(cols) do
    if c.width then
      widths[i] = c.width
    elseif hidden(c) then
      widths[i] = 0
    else
      usedShare = usedShare + (c.share or 1)
      -- Cumulative split: the shares add up to exactly what is left.
      local upTo = math.floor(left * usedShare / shares)
      widths[i] = upTo - given
      given = upTo
    end
  end
  return widths
end

-- Numbers right-align by default; a header does too when its column says `number = true`.
local function headerAlign(col)
  return col.align or (col.number and "right" or nil)
end

local function rowString(cells, cols, widths, tw, header)
  local parts = {}
  for i, wd in ipairs(widths) do
    if not (cols[i] and hidden(cols[i])) then
      local v = cells[i]
      if type(v) == "number" then
        v = text.number(v)
      end
      local align = cols[i] and (header and headerAlign(cols[i]) or cols[i].align)
      if not header and type(cells[i]) == "number" and align == nil then
        align = "right"
      end
      parts[#parts + 1] = fit(v, wd, align)
    end
  end
  return fit(table.concat(parts, " "), tw)
end

function M.headerRow(t, y, cols, widths)
  local names = {}
  for i, c in ipairs(cols) do
    names[i] = c[1] or c.name or ""
  end
  put(t, 1, y, rowString(names, cols, widths, (t.getSize()), true), "header")
end

-- i odd: black background, even: grey. Numbers go through text.number. One role for the whole row.
function M.zebraRow(t, y, i, cells, cols, widths, role)
  local bg = style.ZEBRA[(i % 2 == 1) and 1 or 2]
  put(t, 1, y, rowString(cells, cols, widths, (t.getSize())), role or "text", bg)
end

-- Label in hint across labelW columns, a space, then the value in the role (default text). On a
-- monochrome target a bad value gets the mark in front.
function M.pair(t, y, labelW, label, value, role)
  local tw = t.getSize()
  role = role or "text"
  local v = text.clean(value)
  if role == "bad" and not style.isColour(t) then
    v = style.MARK.bad .. v
  end
  labelW = math.max(0, math.min(labelW, tw - 1))
  put(t, 1, y, fit(label, labelW) .. " ", "hint")
  local x = labelW + 2
  if x <= tw then
    put(t, x, y, fit(v, tw - x + 1), role)
  end
end

local function percent(done, total)
  if total <= 0 then
    return 0
  end
  return math.max(0, math.min(100, math.floor(done * 100 / total)))
end

-- "[######-----] 60% 6/10", exactly w characters: the bar takes what the suffix leaves.
function M.progressText(done, total, w)
  local pct = percent(done, total)
  local suffix
  if total <= 0 then
    suffix = " 0%"
  else
    suffix = string.format(" %d%% %d/%d", pct, done, total)
  end
  local bar = math.max(0, w - 2 - #suffix)
  local filled = math.floor(bar * pct / 100)
  local s = "[" .. string.rep("#", filled) .. string.rep("-", bar - filled) .. "]" .. suffix
  return fit(s:sub(1, w), w)
end

function M.progress(t, x, y, w, done, total, state)
  local role = STATE_ROLE[state]
  if not role then
    error("unknown progress state " .. tostring(state), 2)
  end
  put(t, x, y, M.progressText(done, total, w), role)
end

-- "[" filled empty "] 500 62%": filled cells are spaces on the role colour (a "#" on monochrome), empty
-- cells the block glyph in hint. Below low the role is bad, else good; without low, text. The tail carries
-- the level (text.number) and the percent as far as they fit (at least MIN_BAR bar cells stay): level and
-- percent, else the level, else the percent, else (too narrow for a bar) the percent alone. On a
-- monochrome target a bad gauge gets the mark in front, like pair.
local MIN_BAR = 4

local function gaugeTail(level, pct, w)
  local lvl = text.number(level)
  for _, tail in ipairs({ "] " .. lvl .. " " .. pct .. "%", "] " .. lvl, "] " .. pct .. "%" }) do
    if w - 1 - #tail >= MIN_BAR then
      return tail
    end
  end
  return nil
end

function M.gauge(t, x, y, w, level, max, low)
  local role = "text"
  if low ~= nil then
    role = level < low and "bad" or "good"
  end
  local colour = style.isColour(t)
  if role == "bad" and not colour and w > 1 then
    put(t, x, y, style.MARK.bad, role)
    x, w = x + 1, w - 1
  end
  local pct = (max or 0) > 0 and math.max(0, math.min(100, math.floor(level * 100 / max))) or 0
  local tail = gaugeTail(level, pct, w)
  if not tail then
    put(t, x, y, fit(pct .. "%", w), role)
    return
  end
  local bar = w - 1 - #tail
  local filled = math.floor(bar * pct / 100)
  local cx = x
  cx = cx + put(t, cx, y, "[", role)
  if filled > 0 then
    cx = cx + put(t, cx, y, string.rep(colour and " " or "#", filled), role, nil, colour)
  end
  if bar - filled > 0 then
    cx = cx + put(t, cx, y, string.rep(glyph.block, bar - filled), "hint")
  end
  put(t, cx, y, tail, role)
  local used = cx + #tail - x
  if used < w then
    put(t, x + used, y, string.rep(" ", w - used), "text")
  end
end

-- The number and an arrow for the direction of the last change; the role says whether that was good.
-- Without upGood nobody knows which way is good: the role stays text.
function M.trendText(n, prev, upGood)
  local s = text.number(n)
  if prev == nil or n == prev then
    return s, "text"
  end
  local up = n > prev
  local arrow = up and glyph.up or glyph.down
  if upGood == nil then
    return s .. arrow, "text"
  end
  return s .. arrow, (up == upGood) and "good" or "bad"
end

-- Largest label length (at least minLen) at which the labels plus `extra` columns fit in tw; nil when
-- even minLen does not fit. lens[i] is each label's length.
local function labelCap(lens, extra, tw, minLen)
  local maxLen = minLen
  for _, n in ipairs(lens) do
    maxLen = math.max(maxLen, n)
  end
  for cap = maxLen, minLen, -1 do
    local sum = extra
    for _, n in ipairs(lens) do
      sum = sum + math.min(n, cap)
    end
    if sum <= tw then
      return cap
    end
  end
  return nil
end

-- Where the tabs go in a tw-wide row, without painting: every tab is placed, and when they do not fit
-- the labels shrink evenly (cut with "~") down to 3 characters. Returns the boxes
-- { x1, x2, index, label } and the number of tabs left out (only when even 3-character labels do not
-- fit). A third result is the last tab, cut at the edge, for painting: { x, s, index } (no box).
function M.measureTabs(tw, names)
  local labels, lens = {}, {}
  for i, name in ipairs(names) do
    labels[i] = text.clean(name)
    lens[i] = #labels[i]
  end
  -- Each tab is " label " (2 columns of padding) and one space between tabs.
  local cap = labelCap(lens, 3 * #names - 1, tw, 3) or 3
  local boxes, edge = {}, nil
  local x = 1
  for i, label in ipairs(labels) do
    local shown = text.clip(label, cap)
    local width = #shown + 2
    if x > tw then
      break
    end
    if x + width - 1 > tw then
      -- Cut at the edge even at 3 characters: shown as cut, and not counted as drawn.
      edge = { x = x, s = " " .. shown .. " ", index = i }
      break
    end
    boxes[#boxes + 1] = { x1 = x, x2 = x + width - 1, index = i, label = shown }
    x = x + width + 1
  end
  return boxes, #names - #boxes, edge
end

-- A tab row; the active tab in select. Paints exactly the boxes measureTabs gives. Returns them with
-- y added, and the number of tabs not drawn.
function M.tabs(t, y, names, active)
  local tw = t.getSize()
  local mono = not style.isColour(t)
  M.row(t, y, "", "text")
  local boxes, missing, edge = M.measureTabs(tw, names)
  for _, box in ipairs(boxes) do
    local s = " " .. box.label .. " "
    if mono and box.index == active then
      s = style.MARK.select:sub(1, 1) .. s:sub(2)
    end
    put(t, box.x1, y, s, box.index == active and "select" or "hint")
    box.y = y
  end
  if edge then
    local part = edge.s:sub(1, tw - edge.x + 1)
    put(t, edge.x, y, part:sub(1, -2) .. "~", edge.index == active and "select" or "hint")
  end
  return boxes, missing
end

-- The pager that replaces the tab row when the tabs do not fit even at 3 characters: "< Log 2/5 >".
-- Its left third goes to the previous page, its right third to the next (both wrap around). Returns
-- the row text (exactly tw columns) and the boxes { x1, x2, index = target page, action }.
function M.measurePager(tw, names, active)
  local n = #names
  local g = style.glyph
  local left, right = "<", ">"
  if g.left and g.right then
    left, right = g.left, g.right
  end
  local avail = math.max(0, tw - 4)
  local count = " " .. active .. "/" .. n
  local name = text.clip(names[active] or "", math.max(0, avail - #count))
  local row = left .. " " .. fit(name .. count, avail) .. " " .. right
  local third = math.max(1, math.floor(tw / 3))
  local boxes = {
    { x1 = 1, x2 = third, index = (active - 2) % n + 1, action = "prev" },
    { x1 = tw - third + 1, x2 = tw, index = active % n + 1, action = "next" },
  }
  return fit(row, tw), boxes
end

-- Paints the pager row; returns its boxes with y added.
function M.pager(t, y, names, active)
  local tw = t.getSize()
  local row, boxes = M.measurePager(tw, names, active)
  put(t, 1, y, row, "select")
  for _, b in ipairs(boxes) do
    b.y = y
  end
  return boxes
end

-- A button is "[ label ]": its label at least ARMED_MIN wide, so arming never moves anything.
local ARMED_MIN = 5

-- Columns a button needs for its whole label (what it gets when the row has room).
function M.buttonWidth(label)
  return math.max(#text.clean(label), ARMED_MIN) + 4
end

-- Where the buttons go in a tw-wide row, without painting. When they do not fit, labels are cut with
-- "~", but never below 5 columns of label; only then whole buttons are left out. Returns the boxes
-- { x1, x2, index, label, inner } and the number of buttons not drawn.
function M.measureButtons(tw, list)
  local labels, lens = {}, {}
  for i, b in ipairs(list) do
    labels[i] = text.clean(b.label)
    lens[i] = math.max(#labels[i], ARMED_MIN)
  end
  local cap = labelCap(lens, 5 * #list - 1, tw, ARMED_MIN) or ARMED_MIN
  local boxes = {}
  local x = 1
  for i, label in ipairs(labels) do
    local inner = math.min(lens[i], cap)
    local width = inner + 4
    if x + width - 1 > tw then
      break
    end
    boxes[#boxes + 1] = { x1 = x, x2 = x + width - 1, index = i, label = label, inner = inner }
    x = x + width + 1
  end
  return boxes, #list - #boxes
end

-- A button row: "[ label ]" in the button's role (default focus), at the boxes measureButtons gives.
-- The armed text is never colour alone: "Tap again" when it fits the box, else "Again", in bad. The
-- flashed button is select. Returns the boxes with y added and the number of buttons not drawn.
function M.buttons(t, y, list, armed, flash)
  local tw = t.getSize()
  M.row(t, y, "", "text")
  local boxes, missing = M.measureButtons(tw, list)
  for _, box in ipairs(boxes) do
    local i = box.index
    local role = list[i].role or "focus"
    local shown = fit(box.label, box.inner)
    if armed == i then
      role = "bad"
      shown = fit(box.inner >= #"Tap again" and "Tap again" or "Again", box.inner)
    elseif flash == i then
      role = "select"
    end
    put(t, box.x1, y, "[ " .. shown .. " ]", role)
    box.y = y
  end
  return boxes, missing
end

-- Blit colours for a role: text colour and background as blit hex. Monochrome: white on black only.
local function roleBlit(t, role)
  local r = style.ROLES[role]
  if not r then
    error("unknown role " .. tostring(role), 3)
  end
  if not style.isColour(t) then
    return "0", "f"
  end
  return colours.toBlit(r.fg), colours.toBlit(r.bg or BG)
end

-- Paints cells ({ ch, inverted }) from column x on row y, cut to the screen, with one blit. Inverted
-- cells swap text and background (a teletext cell that needs the bottom-right pixel).
local function blitCells(t, x, y, cells, fgHex, bgHex)
  local tw, th = t.getSize()
  if y < 1 or y > th then
    return
  end
  local chars, fgs, bgs = {}, {}, {}
  for i, cell in ipairs(cells) do
    local cx = x + i - 1
    if cx >= 1 and cx <= tw then
      chars[#chars + 1] = cell[1]
      fgs[#fgs + 1] = cell[2] and bgHex or fgHex
      bgs[#bgs + 1] = cell[2] and fgHex or bgHex
    end
  end
  if #chars == 0 then
    return
  end
  t.setCursorPos(math.max(1, x), y)
  t.blit(table.concat(chars), table.concat(fgs), table.concat(bgs))
end

-- A sparkline of the newest 2*w samples in w columns from x, in the role.
function M.spark(t, x, y, w, samples, role)
  local fgHex, bgHex = roleBlit(t, role or "text")
  if w <= 0 then
    return
  end
  blitCells(t, x, y, teletext.sparkline(samples, w), fgHex, bgHex)
end

-- Big text, 3 rows tall from row y, centred; the rest of those rows is cleared. Returns false and
-- draws nothing when it does not fit the width.
function M.big(t, y, s, role)
  local tw = t.getSize()
  local w = teletext.bigWidth(s)
  local fgHex, bgHex = roleBlit(t, role or "text")
  if w > tw then
    return false
  end
  local x = math.floor((tw - w) / 2) + 1
  local rows = teletext.big(s)
  for r = 1, 3 do
    M.row(t, y + r - 1, "", "text")
    blitCells(t, x, y + r - 1, rows[r], fgHex, bgHex)
  end
  return true
end

return M
