-- ui_lib.layout: a pure plan of where everything goes on a screen. No term calls: board draws from the
-- plan with draw and teletext, and a tap is tested against the plan alone (tab and button boxes are
-- decided here, with draw's own measuring functions, so draw paints exactly those boxes).
--
-- plan = layout.plan(model, w, h, view)
--   model: { title, state, action, onTitle, status, headline, headlineRole, rows, table, log, notices,
--            noticePanel, hints, buttons, pages, priorityNotices }; when pages is set, pages[page]
--            ({ name, rows, table, log }) replaces the top-level rows, table and log.
--   view:  { page, scroll, monitor, toast, logLines, samples, armed, flash, changed }
--   Pages: when model.pages is set, pages[page] replaces the top-level rows, table and log (nothing of
--   them is kept); headline, notices, buttons and hints stay global.
--   plan:  { items, w, h, narrow, page, pageCount, tabsY, buttonsY, toastY, list, noticesDropped, noticeCut,
--            buttonsDropped }
-- plan.items is ordered top to bottom, one item per screen row (a big item covers 3). Every item has
-- kind, y, x, w. Kinds and their extra fields:
--   title          title, state, action, tappable
--   tabs           mode = "tabs" | "pager", names, active, boxes, notDrawn. tabs: boxes { x1, x2, y, index,
--                  label }, painted by draw.tabs. When the tabs do not fit even at 3 characters the row
--                  is a pager (text; boxes { x1, x2, y, index = target page, action = "prev" | "next" },
--                  left and right thirds, wrapping), painted by draw.pager
--   big            text, role, rows = 3
--   status         text, role (wrapped, ahead of the body rows)
--   pair           row (source row), label, labelW, value, role, vx, vw, widget = nil | "gauge" |
--                  "progress" | "spark", gauge, progress, samples
--   table_header   cols, widths
--   table_row      index (item number), cells, cols, widths, role
--   log            index (line number), text
--   empty          text
--   notice_heading text, role, index (notice number)
--   notice_text    text, role, noticeRole, index (absent on an overflow count)
--   toast          text, role
--   buttons        list (this row's buttons), first (index of list[1] in model.buttons), armed, flash
--                  (indices into list), boxes = { { x1, x2, y, index (in model.buttons), label,
--                  inner } }, notDrawn
--   footer         left, right
-- plan.list = { kind = "table" | "log", first, last, total, y1, y2, scroll } is the scrollable region.
local style = require("ui_lib.style")
local text = require("ui_lib.text")
local draw = require("ui_lib.draw")
local teletext = require("ui_lib.teletext")

local M = {}

M.DEFAULT_EMPTY = "Nothing here yet."
M.MAX_BUTTON_ROWS = 2
-- A sparkline needs this many columns, else the row shows the latest sample as a number.
M.SPARK_MIN = 10
M.SPARK_MAX = 30
-- A long label never takes more than all but this many columns of the row for itself.
M.VALUE_MIN = 8

local function clamp(n, lo, hi)
  return math.max(lo, math.min(hi, n))
end

local function int(n, default)
  n = tonumber(n)
  if n == nil or n ~= n then
    return default
  end
  return math.floor(n)
end

-- s ends in "~", within w columns.
local function mark(s, w)
  if s:sub(-1) == "~" and #s <= w then
    return s
  end
  if #s >= w then
    return s:sub(1, math.max(0, w - 1)) .. "~"
  end
  return s .. "~"
end

local function asTable(v)
  if type(v) == "table" then
    return v
  end
  return { v }
end

local function notices(model)
  local out = {}
  for i, n in ipairs(type(model.notices) == "table" and model.notices or {}) do
    n = asTable(n)
    local body = n.text
    out[i] = {
      heading = text.clean(n.heading),
      body = (body ~= nil and tostring(body) ~= "") and tostring(body) or nil,
      role = n.role or "text",
    }
  end
  return out
end

local function sizeNotices(list, w, priority)
  local sized = {}
  for i, n in ipairs(list) do
    local headings = priority and text.wrap(n.heading, w) or { text.clip(n.heading, w) }
    local lines = n.body and text.wrap(n.body, w) or {}
    sized[i] = { n = i, role = n.role, headings = headings, lines = lines, height = #headings + #lines }
  end
  return sized
end

-- Each fitter returns the kept notices in input order, the number dropped, the rows used and
-- whether the last visible line needs a cut mark.
local function fitNotices(list, w, area)
  local sized = sizeNotices(list, w, false)
  local kept, used = {}, 0
  for i = #sized, 1, -1 do
    if used + sized[i].height > area then
      break
    end
    used = used + sized[i].height
    table.insert(kept, 1, sized[i])
  end
  local cut = false
  if #kept == 0 and #sized > 0 and area >= 1 then
    -- Even the newest one is taller than the space: the one case where a notice is cut.
    kept[1] = sized[#sized]
    kept[1].height = area
    used = area
    cut = true
  end
  local dropped = #sized - #kept
  local newest = kept[#kept]
  if newest and dropped > 0 then
    local suffix = " (+" .. dropped .. ")"
    newest.headings[1] = text.clip(list[newest.n].heading, w - #suffix) .. suffix
  end
  return kept, dropped, used, cut
end

local function fitPriorityNotices(list, w, area)
  local sized = sizeNotices(list, w, true)
  local kept, used = {}, 0
  if area < 1 then
    return {}, #sized, 0, false
  end
  for _, n in ipairs(sized) do
    if used + n.height > area then
      break
    end
    kept[#kept + 1] = n
    used = used + n.height
  end
  if #kept == 0 and #sized > 0 and area >= 1 then
    local first = sized[1]
    first.height = area
    return { first }, #sized - 1, area, true
  end
  -- Make room for the "+n more" row if a lower-priority notice fills the last row. When one
  -- notice fills all the room no row is left: the plan puts the count in the footer.
  if #kept > 1 and #kept < #sized and used == area then
    used = used - table.remove(kept).height
  end
  return kept, #sized - #kept, used, false
end

-- One heading for an ordered list. Keep a whole prefix, or show as much of the first notice as fits.
local function fitNoticePanel(panel, list, w, area)
  local dropped = #list
  if area < 1 then
    return {}, dropped, 0, true
  end
  local heading = { role = "focus", lines = {} }
  local kept, used = { heading }, 1
  local cut = false
  if area == 1 and #list > 0 then
    -- If there is only one row, show the notice text there.
    kept, used, cut = {}, 0, true
  end
  if #list == 0 then
    local lines = text.wrap(panel.empty or "none", w)
    if used + #lines <= area then
      heading.lines = lines
      used = used + #lines
    end
  else
    for i, n in ipairs(list) do
      local lines = n.lines
      local left = area - used
      if #lines > left then
        if i > 1 then
          break
        end
        lines = {}
        for row = 1, left do
          lines[row] = n.lines[row]
        end
        lines[left] = mark(lines[left], w)
        cut = true
      end
      kept[#kept + 1] = { n = i, role = n.role, lines = lines }
      used = used + #lines
      dropped = dropped - 1
    end
  end
  local suffix = dropped > 0 and (" (+" .. dropped .. ")") or ""
  heading.headingText = text.clip(text.clip(panel.heading, w - #suffix) .. suffix, w)
  return kept, dropped, used, cut
end

-- Rows of buttons: each { first, last } over model.buttons. One row when the whole labels fit, else
-- wrapped by their whole width; when even the shortest buttons need more than MAX_BUTTON_ROWS rows,
-- the rest are dropped (counted).
local function buttonRows(list, w)
  if #list == 0 then
    return {}, 0
  end
  local function pack(widthOf)
    local rows, first, used = {}, 1, 0
    for i, b in ipairs(list) do
      local need = widthOf(b) + (i > first and 1 or 0)
      if i > first and used + need > w then
        rows[#rows + 1] = { first = first, last = i - 1 }
        first, used, need = i, 0, widthOf(b)
      end
      used = used + need
    end
    rows[#rows + 1] = { first = first, last = #list }
    return rows
  end
  local rows = pack(function(b)
    return draw.buttonWidth(b.label)
  end)
  if #rows > M.MAX_BUTTON_ROWS then
    rows = pack(function()
      return draw.buttonWidth("")
    end)
  end
  local dropped = 0
  while #rows > M.MAX_BUTTON_ROWS do
    local r = table.remove(rows)
    dropped = dropped + (r.last - r.first + 1)
  end
  return rows, dropped
end

local function pairItems(rows, w, view)
  local items = {}
  local list = {}
  local labelMax = 0
  for i, r in ipairs(rows) do
    r = type(r) == "table" and r or { nil, r }
    local row = {
      label = text.clean(r.label ~= nil and r.label or r[1]),
      value = r.value ~= nil and r.value or r[2],
      role = r.role or r[3] or "text",
      raw = r,
    }
    list[i] = row
    labelMax = math.max(labelMax, #row.label)
  end
  local labelW = math.max(0, math.min(labelMax, w - 1 - M.VALUE_MIN))
  local vx = labelW + 2
  local vw = w - labelW - 1
  for i, row in ipairs(list) do
    local r = row.raw
    local item = {
      kind = "pair", x = 1, w = w, row = i, label = text.clip(row.label, labelW), labelW = labelW,
      role = row.role, vx = vx, vw = vw, value = "",
    }
    if type(r.gauge) == "table" then
      item.widget, item.gauge = "gauge", r.gauge
    elseif type(r.progress) == "table" then
      item.widget, item.progress = "progress", r.progress
    elseif r.spark ~= nil then
      local samples = view.samples and view.samples[r.spark] or {}
      if vw >= M.SPARK_MIN then
        item.widget, item.samples = "spark", samples
        item.vw = math.min(vw, M.SPARK_MAX)
      else
        local last = samples[#samples]
        item.value = type(last) == "number" and text.number(last) or "-"
      end
    else
      local v = row.value
      if type(v) == "number" then
        v = text.number(v)
      end
      v = text.clean(v)
      local arrow = r.arrow ~= nil and text.clean(r.arrow) or ""
      if #arrow > 0 then
        item.value = text.clip(v, math.max(0, vw - #arrow)) .. arrow
      else
        item.value = text.clip(v, vw)
      end
    end
    items[i] = item
  end
  return items
end

-- Table rows as items without y; header and rows share the column widths.
local function tableItems(tbl, w)
  local cols = type(tbl.columns) == "table" and #tbl.columns > 0 and tbl.columns or { { name = "", share = 1 } }
  local widths = draw.columns(cols, w)
  local header = { kind = "table_header", x = 1, w = w, cols = cols, widths = widths }
  local rows = {}
  for i, cells in ipairs(type(tbl.items) == "table" and tbl.items or {}) do
    cells = asTable(cells)
    rows[i] = { kind = "table_row", x = 1, w = w, index = i, cells = cells, cols = cols, widths = widths, role = cells.role }
  end
  return header, rows
end

local function emptyItems(sentence, w)
  local items = {}
  for _, line in ipairs(text.wrap(sentence or M.DEFAULT_EMPTY, w)) do
    items[#items + 1] = { kind = "empty", x = 1, w = w, text = line }
  end
  return items
end

-- Everything the body would show with unlimited room, in sections.
local function bodySections(content, w, view)
  local s = { pairs = {}, tableRows = {}, logRows = {}, empties = {} }
  if type(content.rows) == "table" then
    s.pairs = pairItems(content.rows, w, view)
  end
  if type(content.table) == "table" then
    s.header, s.tableRows = tableItems(content.table, w)
    if #s.tableRows == 0 then
      s.tableEmpty = emptyItems(content.table.empty, w)
    end
  end
  if type(content.log) == "table" then
    local lines = type(view.logLines) == "table" and view.logLines or {}
    s.logTotal = #lines
    for i, line in ipairs(lines) do
      s.logRows[i] = { kind = "log", x = 1, w = w, index = i, text = text.clip(line, w) }
    end
    if #lines == 0 then
      s.logEmpty = emptyItems(content.log.empty, w)
    end
  end
  return s
end

local function naturalRows(s)
  local n = #s.pairs
  if s.header then
    n = n + 1 + math.max(#s.tableRows, s.tableEmpty and #s.tableEmpty or 0)
  end
  if s.logRows and (#s.logRows > 0 or s.logEmpty) then
    n = n + math.max(#s.logRows, s.logEmpty and #s.logEmpty or 0)
  end
  return n
end

-- Appends the body items to the plan, from row y0, at most rows rows: whatever does not fit is dropped
-- from the end; the first scrollable list shows the window `scroll` asks for.
local function placeBody(plan, s, y0, rows, scroll)
  local y = y0
  local left = rows
  local scrollUsed = false

  local function add(item)
    item.y = y
    plan.items[#plan.items + 1] = item
    y = y + 1
    left = left - 1
  end

  -- A window of a list; fromEnd: scroll counts back from the newest line.
  local function window(list, kind, fromEnd)
    local total = #list
    local n = math.min(total, left)
    if n <= 0 then
      return
    end
    local sc = scrollUsed and 0 or scroll
    scrollUsed = true
    sc = clamp(sc, 0, total - n)
    local first = fromEnd and (total - sc - n + 1) or (sc + 1)
    local y1 = y
    for i = first, first + n - 1 do
      add(list[i])
    end
    plan.list = plan.list or { kind = kind, first = first, last = first + n - 1, total = total, y1 = y1, y2 = y - 1, scroll = sc }
  end

  for _, p in ipairs(s.pairs) do
    if left > 0 then
      add(p)
    end
  end
  if s.header and left > 0 then
    add(s.header)
    if s.tableEmpty then
      for _, e in ipairs(s.tableEmpty) do
        if left > 0 then
          add(e)
        end
      end
    else
      window(s.tableRows, "table", false)
    end
  end
  if #s.logRows > 0 then
    window(s.logRows, "log", true)
  elseif s.logEmpty then
    for _, e in ipairs(s.logEmpty) do
      if left > 0 then
        add(e)
      end
    end
  end
end

-- The footer when notices were hidden and no row is left for the count. In order of importance:
-- the count ("+n more", else "+n"), the changed time, then the hints (right side). The footer needs
-- one space between its sides (draw.footer). Fall back step by step: short count, fewer hints (whole
-- entries, from the end), no hints, and only then no time. Never a "~" that hides what follows.
local function footerWithCount(w, dropped, changedText, hints)
  local parts = {}
  hints = text.clean(hints)
  local from = 1
  while hints ~= "" do
    local at = hints:find("  ", from, true)
    if not at then
      parts[#parts + 1] = hints:sub(from)
      break
    end
    if at > from then
      parts[#parts + 1] = hints:sub(from, at - 1)
    end
    from = at + 2
  end
  local function tryCount(count)
    local left = count .. (changedText and "  " .. changedText or "")
    for keep = #parts, 0, -1 do
      local right = table.concat(parts, "  ", 1, keep)
      if #left + 1 + #right <= w then
        return left, right, keep == #parts
      end
    end
  end
  local left, right, whole = tryCount("+" .. dropped .. " more")
  if whole then
    return left, right
  end
  left, right = tryCount("+" .. dropped)
  if left then
    return left, right
  end
  return text.clip("+" .. dropped, w), ""
end

function M.plan(model, w, h, view)
  model = type(model) == "table" and model or {}
  view = type(view) == "table" and view or {}
  w = int(w, 0)
  h = int(h, 0)
  local plan = {
    items = {}, w = w, h = h, narrow = w < style.MIN_W, page = 1, pageCount = 0,
    noticesDropped = 0, buttonsDropped = 0,
  }
  local items = plan.items
  local function add(item)
    items[#items + 1] = item
    return item
  end
  -- Paints the kept notices from row y. A panel's kept list carries headingText and lines (already
  -- cut-marked by fitNoticePanel); otherwise each notice has headings and lines, `cut` marks the last
  -- visible line and `overflowCount` adds the "+n more" line.
  local function addNotices(kept, y, cut, overflowCount)
    for i, k in ipairs(kept) do
      if k.headings then
        for r = 1, k.height do
          local heading = k.headings[r]
          local line = heading or k.lines[r - #k.headings]
          if cut and i == #kept and r == k.height then
            line = mark(line, w)
          end
          add({
            kind = r == 1 and "notice_heading" or "notice_text", y = y, x = 1, w = w, text = line,
            role = heading and k.role or "text", noticeRole = r > 1 and k.role or nil, index = k.n,
          })
          y = y + 1
        end
      else
        if k.headingText then
          add({ kind = "notice_heading", y = y, x = 1, w = w, text = k.headingText, role = k.role, index = k.n })
          y = y + 1
        end
        for _, line in ipairs(k.lines) do
          add({ kind = "notice_text", y = y, x = 1, w = w, text = line, role = "text", noticeRole = k.role, index = k.n })
          y = y + 1
        end
      end
    end
    if overflowCount and overflowCount > 0 then
      add({ kind = "notice_text", y = y, x = 1, w = w, text = text.clip("+" .. overflowCount .. " more", w), role = "hint" })
    end
  end

  add({
    kind = "title", y = 1, x = 1, w = w, title = text.clean(model.title), state = model.state or "ok",
    action = model.action ~= nil and text.clean(model.action) or nil, tappable = model.onTitle ~= nil,
  })

  local noticeList = notices(model)
  local priority = model.priorityNotices == true
  local panel = type(model.noticePanel) == "table" and model.noticePanel or nil
  if panel then
    for _, n in ipairs(noticeList) do
      n.lines = text.wrap(n.body or n.heading, w)
    end
  end

  -- The smallest targets show the title and give their remaining rows to the grouped panel.
  -- Narrower than the minimum without a panel: the title bar and one notice heading.
  if plan.narrow or h < 3 then
    local index = priority and 1 or #noticeList
    local n = noticeList[index]
    if panel and h >= 2 then
      local kept, dropped, rows = fitNoticePanel(panel, noticeList, w, h - 1)
      plan.noticesDropped = dropped
      addNotices(kept, h - rows + 1)
    elseif plan.narrow and n and h >= 2 then
      add({ kind = "notice_heading", y = 2, x = 1, w = w, text = text.clip(n.heading, w), role = n.role, index = index })
    end
    return plan
  end

  -- Pages and the tab row.
  local content = model
  local pages = type(model.pages) == "table" and model.pages or {}
  plan.pageCount = #pages
  if #pages > 0 then
    plan.page = clamp(int(view.page, 1), 1, #pages)
    content = asTable(pages[plan.page])
  end
  local top = 1
  if #pages >= 2 then
    local names = {}
    for i, p in ipairs(pages) do
      names[i] = text.clean(asTable(p).name)
    end
    local boxes, notDrawn = draw.measureTabs(w, names)
    top = 2
    plan.tabsY = 2
    if notDrawn > 0 then
      -- Not even 3-character tabs fit: a pager, so every page stays reachable.
      local row
      row, boxes = draw.measurePager(w, names, plan.page)
      for _, b in ipairs(boxes) do
        b.y = 2
      end
      add({ kind = "tabs", mode = "pager", y = 2, x = 1, w = w, names = names, active = plan.page, text = row, boxes = boxes, notDrawn = 0 })
    else
      for _, b in ipairs(boxes) do
        b.y = 2
      end
      add({ kind = "tabs", mode = "tabs", y = 2, x = 1, w = w, names = names, active = plan.page, boxes = boxes, notDrawn = 0 })
    end
  end

  -- Reserve the grouped heading and first notice before measuring the status and optional rows.
  -- The status and the optional body give way to the most important notice in every mode: the
  -- first (panel, priority) or the newest (default) whole, plus a "+n more" row in priority mode.
  local reserved = 0
  if panel then
    local first = noticeList[1]
    reserved = 1 + (first and #first.lines or 0)
  elseif #noticeList > 0 then
    local pick = priority and noticeList[1] or noticeList[#noticeList]
    reserved = sizeNotices({ pick }, w, priority)[1].height + ((priority and #noticeList > 1) and 1 or 0)
  end
  -- The first button row (the action row) outranks the status too: it keeps one of the rows.
  local buttonList = type(model.buttons) == "table" and model.buttons or {}
  local brows
  brows, plan.buttonsDropped = buttonRows(buttonList, w)
  local room = math.max(0, h - top - 1 - reserved - (#brows >= 1 and 1 or 0))
  local summary = model.status
  if type(summary) == "table" and summary.text ~= nil then
    local lines = text.wrap(summary.text, w)
    for i = 1, math.min(room, #lines) do
      top = top + 1
      add({ kind = "status", y = top, x = 1, w = w,
        text = i == room and i < #lines and mark(lines[i], w) or lines[i], role = summary.role or "text" })
    end
  end

  -- The bottom, from the footer up: buttons, toast, notices. Space between top and the footer.
  local space = h - top - 1
  local toast = view.toast
  local toastRole = "text"
  if type(toast) == "table" then
    toastRole = toast.role or toastRole
    toast = toast.text
  end
  local hasToast = toast ~= nil and tostring(toast) ~= ""
  -- Rows are given up in this order: body rows, the toast, the second button row; then older notices
  -- are dropped (oldest first, behind the more-marker) or cut. The first button row (the action row)
  -- never gives way to notices: it goes only when the screen is too small to show it, that is with
  -- less than 1 row of room, or less than 2 while there are notices (so one notice row stays), or
  -- less than 3 with a grouped panel (heading plus one notice row). The
  -- first state in which every notice fits whole wins; when none does, the barest one (no toast, the
  -- floor of button rows) is used.
  local nb = #brows
  local floor = 0
  -- A grouped panel needs its heading row and one notice row besides the button row.
  local needed = panel and 3 or (#noticeList > 0 and 2 or 1)
  if nb >= 1 and space >= needed then
    floor = 1
  end
  local states = {}
  for rowsKept = nb, floor, -1 do
    if rowsKept == nb and hasToast then
      states[#states + 1] = { nb = rowsKept, toast = true }
    end
    states[#states + 1] = { nb = rowsKept, toast = false }
  end
  local fit = fitNotices
  if panel then
    fit = function(list, width, area)
      return fitNoticePanel(panel, list, width, area)
    end
  elseif priority then
    fit = fitPriorityNotices
  end
  local kept, dropped, noticeRows, cut, chosen
  for i, st in ipairs(states) do
    local chrome = st.nb + (st.toast and 1 or 0)
    -- The chrome itself must fit; the last state (the floor) always does.
    if chrome <= space or i == #states then
      kept, dropped, noticeRows, cut = fit(noticeList, w, math.max(0, space - chrome))
      chosen = st
      if (dropped == 0 and not cut) or i == #states then
        break
      end
    end
  end
  for r = chosen.nb + 1, nb do
    plan.buttonsDropped = plan.buttonsDropped + (brows[r].last - brows[r].first + 1)
    brows[r] = nil
  end
  nb = chosen.nb
  hasToast = chosen.toast
  local toastRows = hasToast and 1 or 0
  local noticeArea = space - nb - toastRows
  plan.noticesDropped = dropped
  plan.noticeCut = cut == true -- the last kept notice shows only its beginning (even the first did not fit whole)
  local overflow = priority and not panel and dropped > 0 and noticeRows < noticeArea
  if overflow then
    noticeRows = noticeRows + 1
  end
  -- No row is left for "+n more" (the notices fill all the room): it goes in the footer's left
  -- side, which is free in every state, so no notice text is cut for it.
  local footerCount = priority and not panel and dropped > 0 and not overflow

  -- The body gets what the notices leave; big text only when the screen is 3 times taller than the
  -- plan needs without it.
  local sections = bodySections(content, w, view)
  local bodyRows = noticeArea - noticeRows
  local bodyTop = top + 1
  local headline = model.headline ~= nil and text.clean(model.headline) or ""
  if view.monitor and #headline > 0 and teletext.bigWidth(headline) <= w then
    local needed = top + naturalRows(sections) + noticeRows + toastRows + nb + 1
    if h >= 3 * needed then
      add({ kind = "big", y = bodyTop, x = 1, w = w, text = headline, role = model.headlineRole or "text", rows = 3 })
      bodyTop = bodyTop + 3
      bodyRows = bodyRows - 3
    end
  end
  placeBody(plan, sections, bodyTop, math.max(0, bodyRows), int(view.scroll, 0))

  -- Notices end right above the toast.
  addNotices(kept, h - nb - toastRows - noticeRows, cut, overflow and dropped or 0)

  if hasToast then
    plan.toastY = h - 1 - nb
    add({ kind = "toast", y = plan.toastY, x = 1, w = w, text = text.clip(toast, w), role = toastRole })
  end

  for r, row in ipairs(brows) do
    local slice = {}
    for i = row.first, row.last do
      slice[#slice + 1] = buttonList[i]
    end
    local rowY = h - nb + r - 1
    local boxes, notDrawn = draw.measureButtons(w, slice)
    for _, b in ipairs(boxes) do
      b.y = rowY
      b.index = b.index + row.first - 1
    end
    local function local_(i)
      i = int(i, nil)
      if i and i >= row.first and i <= row.last then
        return i - row.first + 1
      end
    end
    plan.buttonsY = plan.buttonsY or rowY
    add({
      kind = "buttons", y = rowY, x = 1, w = w, list = slice, first = row.first, boxes = boxes, notDrawn = notDrawn,
      armed = local_(view.armed), flash = local_(view.flash),
    })
  end

  local changedText
  if view.changed ~= nil then
    local when = type(view.changed) == "number" and text.clock(view.changed) or text.clean(view.changed)
    changedText = "changed " .. when
  end
  local left, right
  if footerCount then
    left, right = footerWithCount(w, dropped, changedText, model.hints)
  else
    left, right = text.clip(changedText or "", w), text.clip(model.hints, w)
  end
  add({ kind = "footer", y = h, x = 1, w = w, left = left, right = right })
  return plan
end

return M
