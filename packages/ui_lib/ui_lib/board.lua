-- ui_lib.board: the status board. A program describes what to show with set / log / sample; the board
-- lays it out (ui_lib.layout) and draws it (ui_lib.draw) on the terminal and every monitor attached
-- directly to a side. set, log and sample never draw: they mark the board dirty and queue one EVENT.
-- loop() merges the changes of 0.25 s into one redraw (at most 4 a second) and does no work while idle.
--
--   local b = board.new({ title = "Crafter", sound = true })
--   b:set({ state = "busy", rows = { { "Crafting", "Piston x4", "focus" } }, hints = "Q quit" })
--   b:log("crafted 4 Piston"); b:sample("items", 4)
--   parallel.waitForAny(function() b:loop() end, myLoop)
--
-- Model fields (b:set merges; a field set to false clears it, except sound, which is a boolean setting):
--   title (opts), state ("ok" | "busy" | "wait" | "error" | "off"), action, onTitle, status, headline,
--   headlineRole, rows, table, log, notices, priorityNotices, noticePanel, hints, buttons, pages, sound.
--   See ui_lib.layout.
--   status: { text, role? }, wrapped above the body.
--   noticePanel: { heading, empty? }, groups notices under one heading in highest-priority-first order.
--   rows: { label, value, role } or { label =, value =, role =, gauge =, progress =, spark = name,
--   trend = true | "up_good" | "up_bad" }. The board resolves a trend: it remembers the previous number
--   per row label (per page) and gives a row whose number changed an arrow (glyph.up / glyph.down) and,
--   for "up_good" / "up_bad", the role good or bad. The arrow shows the direction of the last change and
--   stays until the number changes again; a number that never changed shows none.
--   log: one buffer; every log block (top-level or inside any page) shows all its lines with its own empty text.
--   table / log without an empty sentence get "Nothing here yet." (also inside pages).
--   table items can set a role alongside the numeric cells.
--   priorityNotices wraps notice headings and fits notices from the beginning of the list.
--
-- A set that changes nothing (deep compare) does not redraw and does not move "changed". Peripheral and
-- resize events rescan at once but draw through the same merge timer as set (4 redraws a second at most).
--
-- Input (b:handle): monitor_touch / mouse_click (button 1 on the terminal) are tested against the plan last
-- drawn on that target: title row -> model.onTitle(); a tab or pager box -> that page; the list region's
-- top half scrolls up one screen, the bottom half down; anything else does nothing. Keys: bindings from
-- b:onKey(key, fn, hint) first (keys.* numbers on `key`, lowercase characters on `char`), else
-- Up/Down scroll one row, PageUp/PageDown one screen, Left/Right switch page (wrapping). Page and scroll
-- are one state for the whole board (b.page, b.scroll = b.view.page, b.view.scroll); a page change
-- resets scroll. Input changes go through mark(false): throttled, and "changed" does not move.
--
-- After each plan the clamped page and list scroll of the first target that drew are written back into
-- b.view, so a list that shrank (or a page that went away) cannot leave a stale position behind.
--
-- Buttons: model.buttons = { { label, role, fn, confirm = true }, ... }. A tap (terminal click or monitor
-- touch) on a drawn button box flashes it in the select role for one redraw and calls fn; errors from fn
-- propagate out of b:handle, like key handlers. A confirm button (destructive) is armed by its first tap
-- (drawn bad, "Tap again") and runs fn on a second tap within ARM_SECS; tapping another button, changing
-- the button list, or the timeout disarms it. The one ARM_SECS timer exists only while a button is armed.
--
-- b:toast(text, secs): one line above the buttons for secs (default TOAST_SECS); a newer toast replaces
-- the older one and its timer. A toast has no role argument and is always drawn in "text": it can never
-- look like an error. The timer exists only while a toast shows.
--
-- Sound: only with a speaker attached directly to a side and set({ sound = false }) not given. Entering
-- state "error" plays a low note, and while the error lasts the note repeats every ERROR_REPEAT seconds,
-- ERROR_MAX notes in all. A due repeat waits for any pending deferred update. The repeat timer exists
-- only while in error with notes left. The second tap on an armed button plays a click. Without a speaker
-- nothing happens, and nothing plays while things are fine.
--
-- Idle: with no button armed, no toast and no error note pending, the board has no timer but the 0.25 s
-- merge timer between a mark and its redraw. Timer events are matched by id; other timers are never touched.
-- b:defer(fn) uses that merge timer to run the latest pending callback before deciding whether to draw.
--
-- b:reset() drops everything the program set (model but title and sound, key bindings, log, samples, page,
-- armed button, toast, deferred callback) with their timers; ui_lib.app uses it for errors and retries.
--
-- opts.presence (a net_lib.presence, duck-typed: fromBoard and handle are required): after a set or reset
-- that really changed the model, b:set calls presence:fromBoard(b:model()); b:handle passes rednet_message,
-- timer, peripheral and peripheral_detach events to presence:handle first. Both calls are pcall'd: a presence bug never
-- breaks the screen. Without presence nothing here changes.
--
-- Fields: b.view = { page, scroll, toast, armed, flash } is the view state handed to layout,
-- b.targets[i].plan the plan last drawn on that target (for hit tests), b:handle(ev, ...) is one event,
-- b:redraw() draws now.
local style = require("ui_lib.style")
local text = require("ui_lib.text")
local draw = require("ui_lib.draw")
local layout = require("ui_lib.layout")
local targets = require("ui_lib.targets")

local M = {}

M.EVENT = "ui_lib_board"
M.MERGE = 0.25
M.LOG_MAX = 20
M.SAMPLE_MAX = 60
M.TOAST_SECS = 8
M.ARM_SECS = 3
M.ERROR_REPEAT = 60
M.ERROR_MAX = 10
M.CLICK = { "hat", 0.5, 12 }
M.ALARM = { "bass", 1, 0 }

local Board = {}
-- b.page and b.scroll read and write the view state handed to layout (b.view).
Board.__index = function(t, k)
  if k == "page" or k == "scroll" then
    return rawget(t, "view")[k]
  end
  return Board[k]
end
Board.__newindex = function(t, k, v)
  if k == "page" or k == "scroll" then
    rawget(t, "view")[k] = v
  else
    rawset(t, k, v)
  end
end

local function defaultEnv(env)
  env = env or {}
  return {
    queueEvent = env.queueEvent or os.queueEvent,
    startTimer = env.startTimer or os.startTimer,
    cancelTimer = env.cancelTimer or os.cancelTimer,
    pullEvent = env.pullEvent or os.pullEvent,
    time = env.time or function()
      return os.time()
    end,
    -- Seconds, for rate limits (os.time is in-game hours and wraps at midnight).
    clock = env.clock or function()
      return os.epoch("utc") / 1000
    end,
  }
end

function M.new(opts)
  if type(opts) ~= "table" or type(opts.title) ~= "string" then
    error("board.new: opts.title (string) is required", 2)
  end
  if opts.presence ~= nil and not (type(opts.presence) == "table" and type(opts.presence.fromBoard) == "function"
      and type(opts.presence.handle) == "function") then
    error("board.new: opts.presence must be a table with fromBoard and handle functions", 2)
  end
  if opts.sound ~= nil and type(opts.sound) ~= "boolean" then
    error("board.new: opts.sound must be a boolean", 2)
  end
  if opts.monitorMinWidth ~= nil and (type(opts.monitorMinWidth) ~= "number"
      or not (opts.monitorMinWidth > 0 and opts.monitorMinWidth < math.huge)) then
    error("board.new: opts.monitorMinWidth must be a positive finite number", 2)
  end
  local self = setmetatable({
    env = defaultEnv(opts.env),
    peripheral = opts.peripheral or peripheral,
    term = opts.term or term.current(),
    presence = opts.presence, -- a net_lib.presence (duck-typed): fed on every real change, gets network events
    monitorMinWidth = opts.monitorMinWidth,
    m = { title = opts.title, sound = opts.sound ~= false },
    logLines = {},
    samples = {},
    prev = {},
    targets = {},
    scaled = {},
    view = { page = 1, scroll = 0 },
    bindings = {}, -- key (number, or lowercase character) -> { fn, hint }
    bindingOrder = {},
    dirty = false,
    queued = false,
    timer = nil,
    armTimer = nil, -- only while a confirm button is armed
    toastTimer = nil, -- only while a toast shows
    errTimer = nil, -- only while in error with notes left
    armDue = nil, toastDue = nil, errDue = nil, -- clock() deadlines of those three timers, for wake()
    errPending = nil, -- repeat due while a deferred update is pending
    errActive = false, -- this error episode has been handled (note played or no speaker)
    errPlays = 0, -- notes played since the last calm period; kept across error episodes
    lastNote = nil, -- clock() of the last alarm note
    leftError = nil, -- clock() when the board last left error (nil while in error or never in error)
    changed = nil,
    draws = 0,
  }, Board)
  self:rescan()
  -- The first loop draws the board even before the program sets anything.
  self:mark(false)
  return self
end

local function queueMerge(self)
  if not self.queued then
    self.queued = true
    self.env.queueEvent(M.EVENT)
  end
end

-- Marks the board dirty and queues one merge event. A real change also moves the footer's "changed" time.
function Board:mark(changed)
  self.dirty = true
  if changed ~= false then
    self.changed = self.env.time()
  end
  queueMerge(self)
end

function Board:defer(fn)
  if type(fn) ~= "function" then
    error("board:defer needs a function", 2)
  end
  self.deferred = fn
  queueMerge(self)
end

local function repeatError(self)
  if not self.errActive then return end
  if self.deferred then
    self.errPending = true
  else
    self:errorNote()
  end
end

-- Repairs the board after something that waits and discards events ran in this coroutine (rednet.host's
-- lookup, http.get, read(), sleep, a key or button callback that does turtle work). Such a wait can eat
-- the queued redraw event and any timer the board had running, which would leave `queued` or a timer id
-- set forever and the board frozen. wake(), deterministically:
--   * clears `queued` and cancels any merge timer. A dirty board or pending callback queues the event again;
--   * the arm, toast and error-repeat timers keep a clock() deadline: one whose deadline has passed is
--     handled as if it fired now; one still running is cancelled and
--     started again for the remaining time (the same deadline, so nothing is ever extended).
-- A clean board with no timers does nothing: idle stays zero work. loop() calls it first and after every
-- key, char or button callback; ui_lib.app calls it before the error screen's own loop. A program needs
-- no call of its own, as long as the wait happens in a callback or before b:loop().
function Board:wake()
  local env = self.env
  self.queued = false
  if self.timer ~= nil then
    env.cancelTimer(self.timer)
    self.timer = nil
  end
  local now = env.clock()
  if self.armTimer ~= nil then
    env.cancelTimer(self.armTimer)
    self.armTimer = nil
    local left = (self.armDue or now) - now
    if left <= 0 then
      if self.view.armed ~= nil then
        self.view.armed = nil
        self:mark(false)
      end
    else
      self.armTimer = env.startTimer(left)
    end
  end
  if self.toastTimer ~= nil then
    env.cancelTimer(self.toastTimer)
    self.toastTimer = nil
    local left = (self.toastDue or now) - now
    if left <= 0 then
      self.view.toast = nil
      self:mark(false)
    else
      self.toastTimer = env.startTimer(left)
    end
  end
  if self.errTimer ~= nil then
    env.cancelTimer(self.errTimer)
    self.errTimer = nil
    local left = (self.errDue or now) - now
    if left <= 0 then
      repeatError(self)
    else
      self.errTimer = env.startTimer(left)
    end
  end
  if self.dirty or self.deferred then
    queueMerge(self)
  end
end

-- Binds a key to fn; hint (optional) is listed in the footer, before the program's own hints. key is a
-- keys.* number (matched against `key` events) or a one-character string (matched, lowercased, against
-- `char` events). Binding a key again replaces the old binding and its hint. Program keys win over the
-- built-in scroll and page keys.
function Board:onKey(key, fn, hint)
  if type(key) == "string" and #key == 1 then
    key = key:lower()
  elseif type(key) ~= "number" then
    error("board:onKey: key must be a keys.* number or a one-character string", 2)
  end
  if type(fn) ~= "function" then
    error("board:onKey: fn must be a function", 2)
  end
  if hint ~= nil and type(hint) ~= "string" then
    error("board:onKey: hint must be a string", 2)
  end
  local old = self.bindings[key]
  if not old then
    self.bindingOrder[#self.bindingOrder + 1] = key
  end
  self.bindings[key] = { fn = fn, hint = hint }
  if (old and old.hint) ~= hint then
    self:mark(false)
  end
end

-- The footer's right side: the bound keys' hints (one per key), then the program's own hints.
function Board:footerHints(own)
  local parts = {}
  for _, key in ipairs(self.bindingOrder) do
    local hint = self.bindings[key].hint
    if hint and hint ~= "" then
      parts[#parts + 1] = hint
    end
  end
  if own ~= nil and own ~= "" then
    parts[#parts + 1] = own
  end
  if #parts == 0 then
    return own
  end
  return table.concat(parts, "  ")
end

-- Booleans and required strings are validated even when false (false does not clear them).
local SCALAR_ONLY = { sound = true, title = true }

local function copy(t)
  local out = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

-- A deep copy of plain data (tables copied, everything else, functions included, kept by identity).
local function deepCopy(v, seen)
  if type(v) ~= "table" then
    return v
  end
  seen = seen or {}
  if seen[v] then
    return seen[v]
  end
  local out = {}
  seen[v] = out
  for k, x in pairs(v) do
    out[deepCopy(k, seen)] = deepCopy(x, seen)
  end
  return setmetatable(out, getmetatable(v))
end

-- Equal as data: tables compared recursively, everything else by ==. Two functions in the same place
-- are always equal (callbacks are not data: a program that builds fresh closures on every poll changes
-- nothing); set stores the newest one, so a tap calls the latest closure.
local function deepEqual(a, b, seen)
  if a == b then
    return true
  end
  if type(a) == "function" and type(b) == "function" then
    return true
  end
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  seen = seen or {}
  if seen[a] == b then
    return true
  end
  seen[a] = b
  for k, v in pairs(a) do
    if not deepEqual(v, b[k], seen) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

local function checkRole(role, what)
  if role ~= nil and style.ROLES[role] == nil then
    error("unknown role " .. tostring(role) .. " in " .. what, 0)
  end
end

local function withEmpty(block, what)
  if type(block) ~= "table" then
    error(what .. " must be a table", 0)
  end
  local out = copy(block)
  if out.empty == nil then
    out.empty = layout.DEFAULT_EMPTY
  end
  return out
end

local function normaliseTable(tbl, what)
  local out = withEmpty(tbl, what)
  for i, cells in ipairs(type(out.items) == "table" and out.items or {}) do
    if type(cells) == "table" then
      checkRole(cells.role, what .. " item " .. i)
    end
  end
  return out
end

-- Resolved copies of rows. prev[label] = { value, up }: the last number and the direction of its last
-- change (nil until it changes); the arrow stays until the number changes again. Replaced by the result.
local function resolveRows(rows, prev, what)
  if type(rows) ~= "table" then
    error(what .. " must be a list", 0)
  end
  local out, nextPrev = {}, {}
  for i, r in ipairs(rows) do
    if type(r) ~= "table" then
      error(what .. " row " .. i .. " must be a table", 0)
    end
    local row = copy(r)
    checkRole(r.role or r[3], what .. " row " .. i)
    local trend = r.trend
    if trend ~= nil and trend ~= true and trend ~= false and trend ~= "up_good" and trend ~= "up_bad" then
      error("unknown trend " .. tostring(trend) .. " in " .. what .. " row " .. i, 0)
    end
    if trend then
      local label = r.label ~= nil and r.label or r[1]
      local value = r.value ~= nil and r.value or r[2]
      if type(value) == "number" then
        local before = prev[label]
        local up = before and before.up
        if before and before.value ~= value then
          up = value > before.value
        end
        row.arrow = nil
        if up ~= nil then
          row.arrow = up and style.glyph.up or style.glyph.down
          if trend == "up_good" then
            row.role = up and "good" or "bad"
          elseif trend == "up_bad" then
            row.role = up and "bad" or "good"
          end
        end
        nextPrev[label] = { value = value, up = up }
      else
        nextPrev[label] = prev[label]
      end
    end
    out[i] = row
  end
  return out, nextPrev
end

-- Validates and normalises one patch value; returns the value to store and, for rows, the new memory.
local function normalise(key, v, prev)
  if key == "title" then
    if type(v) ~= "string" then
      error("title must be a string", 0)
    end
    return v
  elseif key == "state" then
    if type(v) ~= "string" or style.STATES[v] == nil then
      error("unknown state " .. tostring(v), 0)
    end
    return v
  elseif key == "sound" or key == "priorityNotices" then
    if type(v) ~= "boolean" then
      error(key .. " must be a boolean", 0)
    end
    return v
  elseif key == "rows" then
    return resolveRows(v, prev.top or {}, "rows")
  elseif key == "table" then
    return normaliseTable(v, key)
  elseif key == "log" then
    return withEmpty(v, key)
  elseif key == "status" then
    if type(v) ~= "table" or type(v.text) ~= "string" then
      error("status needs text (string)", 0)
    end
    checkRole(v.role, key)
    return v
  elseif key == "noticePanel" then
    if type(v) ~= "table" or type(v.heading) ~= "string" or (v.empty ~= nil and type(v.empty) ~= "string") then
      error("noticePanel needs a heading and optional empty text (strings)", 0)
    end
    return v
  elseif key == "notices" then
    if type(v) ~= "table" then
      error("notices must be a list", 0)
    end
    for i, n in ipairs(v) do
      if type(n) == "table" then
        checkRole(n.role, "notice " .. i)
      end
    end
    return v
  elseif key == "headlineRole" then
    checkRole(v, "headlineRole")
    return v
  elseif key == "buttons" then
    if type(v) ~= "table" then
      error("buttons must be a list", 0)
    end
    for i, btn in ipairs(v) do
      if type(btn) ~= "table" or type(btn.label) ~= "string" then
        error("button " .. i .. " needs a label (string)", 0)
      end
      checkRole(btn.role, "button " .. i)
      if btn.fn ~= nil and type(btn.fn) ~= "function" then
        error("button " .. i .. " fn must be a function", 0)
      end
      if btn.confirm ~= nil and type(btn.confirm) ~= "boolean" then
        error("button " .. i .. " confirm must be a boolean", 0)
      end
    end
    return v
  end
  return v
end

-- Merges a patch into the model. A field set to false clears it. Nothing changes when the patch is bad.
function Board:set(patch)
  if type(patch) ~= "table" then
    error("board:set needs a table", 2)
  end
  local staged, memory = {}, {}
  local ok, err = pcall(function()
    for key, v in pairs(patch) do
      if v ~= false or SCALAR_ONLY[key] then
        if key == "pages" then
          if type(v) ~= "table" then
            error("pages must be a list", 0)
          end
          local pages = {}
          for i, p in ipairs(v) do
            if type(p) ~= "table" then
              error("page " .. i .. " must be a table", 0)
            end
            local page = copy(p)
            if p.rows ~= nil then
              page.rows, memory["page" .. i] = resolveRows(p.rows, self.prev["page" .. i] or {}, "page " .. i .. " rows")
            end
            if p.table ~= nil then
              page.table = normaliseTable(p.table, "page " .. i .. " table")
            end
            if p.log ~= nil then
              page.log = withEmpty(p.log, "page " .. i .. " log")
            end
            pages[i] = page
          end
          staged[key] = pages
        elseif key == "rows" then
          staged[key], memory.top = normalise(key, v, self.prev)
        else
          staged[key] = normalise(key, v, self.prev)
        end
      end
    end
  end)
  if not ok then
    error(err, 2)
  end
  local differs = false
  local oldButtons = self.m.buttons
  for key, v in pairs(patch) do
    if v == false and not SCALAR_ONLY[key] then
      if self.m[key] ~= nil then
        differs = true
      end
      self.m[key] = nil
      if key == "rows" then
        self.prev.top = nil
      elseif key == "pages" then
        for scope in pairs(self.prev) do
          if scope ~= "top" then
            self.prev[scope] = nil
          end
        end
      end
    end
  end
  if staged.pages then
    for scope in pairs(self.prev) do
      if scope ~= "top" then
        self.prev[scope] = nil
      end
    end
  end
  for key, v in pairs(staged) do
    v = deepCopy(v)
    if not deepEqual(self.m[key], v) then
      differs = true
    end
    self.m[key] = v -- always the newest value, so callbacks are the latest closures
  end
  for scope, map in pairs(memory) do
    self.prev[scope] = map
  end
  -- A set that changes nothing (a program re-sending its rows on every poll) neither redraws nor
  -- moves the footer's "changed" time.
  if differs then
    self:mark()
    self:feedPresence()
  end
  -- A button is the same button while its position, label, role and confirm are the same (fn is not
  -- part of it): re-sending the list with fresh closures keeps an armed button armed.
  local armed = self.view.armed
  if armed ~= nil then
    local before = type(oldButtons) == "table" and oldButtons[armed]
    local after = type(self.m.buttons) == "table" and self.m.buttons[armed]
    if not (before and after and after.confirm and before.label == after.label and before.role == after.role
        and before.confirm == after.confirm) then
      self:disarm()
    end
  end
  self:syncSound()
end

-- Hands the current model to the presence, if any. A presence bug must never break the screen.
function Board:feedPresence()
  local p = self.presence
  if p then
    pcall(p.fromBoard, p, self:model())
  end
end

-- Appends "HH:MM text" to the bounded log buffer. Without a log block in the model (and without
-- pages) the log shows up by itself.
function Board:log(line)
  local lines = self.logLines
  lines[#lines + 1] = text.clock(self.env.time()) .. " " .. text.clean(line)
  while #lines > M.LOG_MAX do
    table.remove(lines, 1)
  end
  if self.m.log == nil and self.m.pages == nil then
    self.m.log = { empty = layout.DEFAULT_EMPTY }
  end
  self:mark()
end

-- Appends a number to the series `name` (bounded), for a row's `spark = name`.
function Board:sample(name, n)
  if type(name) ~= "string" then
    error("board:sample needs a series name", 2)
  end
  if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
    error("board:sample needs a finite number", 2)
  end
  local series = self.samples[name]
  if not series then
    series = {}
    self.samples[name] = series
  end
  series[#series + 1] = n
  while #series > M.SAMPLE_MAX do
    table.remove(series, 1)
  end
  self:mark()
end

-- Drops everything the program set (model but title and sound, key bindings, log, samples, trend memory,
-- page, scroll, armed button and toast, and their timers) and marks the board dirty. Used by ui_lib.app
-- to put an error screen on a board a crashed program was using, and to hand it back clean for a retry.
-- The error-sound rate limit (lastNote, errPlays) is kept: a crash loop cannot spam the speaker.
-- reset(false) leaves the board clean (no redraw pending): the screen stays as drawn.
function Board:reset(redraw)
  for _, id in ipairs({ "armTimer", "toastTimer", "timer" }) do
    if self[id] ~= nil then
      self.env.cancelTimer(self[id])
      self[id] = nil
    end
  end
  self.deferred = nil
  self.m = { title = self.m.title, sound = self.m.sound }
  self.logLines = {}
  self.samples = {}
  self.prev = {}
  self.bindings = {}
  self.bindingOrder = {}
  self.view = { page = 1, scroll = 0 }
  self:syncSound()
  self:feedPresence()
  if redraw == false then
    self.dirty = false
  else
    self:mark()
  end
end

-- The merged model (a copy), with the log buffer as logLines and the series as samples.
function Board:model()
  local out = copy(self.m)
  out.logLines = copy(self.logLines)
  local samples = {}
  for name, series in pairs(self.samples) do
    samples[name] = copy(series)
  end
  out.samples = samples
  return out
end

-- Paints a plan with draw: every row of the screen is written (rows no item covers are blanked).
local function paint(t, plan)
  local covered = {}
  local function cover(item)
    for y = item.y, item.y + (item.rows or 1) - 1 do
      covered[y] = true
    end
  end
  for _, item in ipairs(plan.items) do
    cover(item)
    local k, y = item.kind, item.y
    if k == "title" then
      draw.title(t, item.title, item.state, item.action)
    elseif k == "tabs" then
      if item.mode == "pager" then
        draw.pager(t, y, item.names, item.active)
      else
        draw.tabs(t, y, item.names, item.active)
      end
    elseif k == "big" then
      draw.big(t, y, item.text, item.role)
    elseif k == "pair" then
      if item.widget == nil then
        draw.pair(t, y, item.labelW, item.label, item.value, item.role)
      else
        draw.pair(t, y, item.labelW, item.label, "", "text")
        if item.widget == "gauge" then
          draw.gauge(t, item.vx, y, item.vw, item.gauge.level or 0, item.gauge.max or 0, item.gauge.low)
        elseif item.widget == "progress" then
          draw.progress(t, item.vx, y, item.vw, item.progress.done or 0, item.progress.total or 0, item.progress.state or "running")
        else
          draw.spark(t, item.vx, y, item.vw, item.samples, item.role)
        end
      end
    elseif k == "table_header" then
      draw.headerRow(t, y, item.cols, item.widths)
    elseif k == "table_row" then
      draw.zebraRow(t, y, item.index, item.cells, item.cols, item.widths, item.role)
    elseif k == "log" then
      draw.row(t, y, item.text, "text")
    elseif k == "empty" then
      draw.row(t, y, item.text, "hint")
    elseif k == "notice_heading" or k == "notice_text" or k == "status" then
      draw.row(t, y, item.text, item.role)
    elseif k == "toast" then
      draw.row(t, y, item.text, item.role)
    elseif k == "buttons" then
      draw.buttons(t, y, item.list, item.armed, item.flash)
    elseif k == "footer" then
      draw.footer(t, item.left, item.right)
    end
  end
  for y = 1, plan.h do
    if not covered[y] then
      draw.row(t, y, "", "text")
    end
  end
end

-- Settles a monitor's text scale once per size: targets.scale only runs when the monitor's scale or
-- size differs from what was settled last, so a step-down result is reused instead of queueing
-- another monitor_resize at every call. Returns false when the monitor failed.
function Board:settle(target)
  local ok, err = pcall(function()
    local dev = target.device
    local w, h = dev.getSize()
    local memo = self.scaled[target.name]
    if memo and memo.w == w and memo.h == h and memo.scale == dev.getTextScale() then
      return
    end
    local scale = targets.scale(dev, self.monitorMinWidth)
    local nw, nh = dev.getSize()
    self.scaled[target.name] = { scale = scale, w = nw, h = nh }
  end)
  if not ok then
    self.lastDropError = tostring(err) -- kept for debugging: why the monitor was dropped
  end
  return ok
end

-- Scans the terminal and the side monitors again. Windows are carried over by peripheral name; a
-- monitor that was not there before is scaled.
function Board:rescan()
  local old = {}
  for _, tg in ipairs(self.targets) do
    old[tg.name] = tg
  end
  local list = {}
  for _, tg in ipairs(targets.scan(self.peripheral, self.term)) do
    local before = old[tg.name]
    if before then
      tg.win, tg.winW, tg.winH = before.win, before.winW, before.winH
      tg.plan = before.plan
      list[#list + 1] = tg
    elseif not tg.monitor or self:settle(tg) then
      list[#list + 1] = tg
    end
  end
  self.targets = list
end

function Board:find(name)
  for i, tg in ipairs(self.targets) do
    if tg.name == name then
      return tg, i
    end
  end
end

-- A merge runs one callback before deciding on a draw. A callback queued by that work stays
-- pending for the next merge. A target whose device is gone is dropped and errors propagate.
local function merge(self, force)
  if self.timer then
    self.env.cancelTimer(self.timer)
    self.timer = nil
  end
  local fn = self.deferred
  self.deferred = nil
  if fn then
    fn()
  end
  if self.errPending then
    self.errPending = nil
    if self.errActive then
      self:errorNote()
    end
  end
  if not force and not self.dirty then
    return
  end
  self.dirty = false
  self.draws = self.draws + 1
  local model = self:model()
  model.hints = self:footerHints(model.hints)
  local failure
  local primary
  local keep = {}
  for _, tg in ipairs(self.targets) do
    local view = copy(self.view)
    view.monitor = tg.monitor
    view.logLines = model.logLines
    view.samples = model.samples
    view.changed = self.changed
    local ok, err, kind = targets.render(tg, function(win, w, h)
      tg.plan = layout.plan(model, w, h, view)
      paint(win, tg.plan)
    end)
    if ok then
      keep[#keep + 1] = tg
      primary = primary or tg.plan
    elseif kind == "draw" then
      failure = failure or err
      keep[#keep + 1] = tg
    elseif not tg.monitor then
      failure = failure or err
      keep[#keep + 1] = tg
    end
  end
  self.targets = keep
  -- A flash lasts one redraw.
  self.view.flash = nil
  -- Write the clamped page and scroll back, so they cannot go stale when a list shrinks.
  if primary and not primary.narrow then
    if primary.pageCount > 0 then
      self.view.page = primary.page
    else
      self.view.page = 1
    end
    if primary.list then
      self.view.scroll = primary.list.scroll
    end
  end
  if failure ~= nil then
    error(failure, 0)
  end
end

function Board:redraw()
  merge(self, true)
end

-- One event. Anything not listed here is ignored and costs nothing.
function Board:handle(ev, p1, p2, p3)
  if self.presence and (ev == "rednet_message" or ev == "timer" or ev == "peripheral" or ev == "peripheral_detach") then
    local p = self.presence
    pcall(p.handle, p, ev, p1, p2, p3)
  end
  if ev == M.EVENT then
    self.queued = false
    if (self.dirty or self.deferred) and not self.timer then
      self.timer = self.env.startTimer(M.MERGE)
    end
  elseif ev == "timer" then
    -- Timer ids are matched exactly: a timer of another program (or one cancelled here) does nothing.
    if p1 == nil then
      return
    end
    if self.timer ~= nil and p1 == self.timer then
      self.timer = nil
      merge(self, false)
    elseif self.toastTimer ~= nil and p1 == self.toastTimer then
      self.toastTimer = nil
      self.view.toast = nil
      self:mark(false)
    elseif self.armTimer ~= nil and p1 == self.armTimer then
      self.armTimer = nil
      self.view.armed = nil
      self:mark(false)
    elseif self.errTimer ~= nil and p1 == self.errTimer then
      self.errTimer = nil
      repeatError(self)
    end
  elseif ev == "peripheral" or ev == "peripheral_detach" then
    if type(p1) == "string" and self:isSide(p1) then
      self:rescan()
      self:mark(false)
    end
  elseif ev == "monitor_resize" then
    local tg = self:find(p1)
    if tg and tg.monitor then
      if not self:settle(tg) then
        self:rescan()
      end
      self:mark(false)
    end
  elseif ev == "term_resize" then
    self:mark(false)
  elseif ev == "monitor_touch" then
    local tg = self:find(p1)
    if tg and tg.monitor then
      self:tap(tg, p2, p3)
    end
  elseif ev == "mouse_click" then
    local tg = self.targets[1]
    if p1 == 1 and tg and not tg.monitor then
      self:tap(tg, p2, p3)
    end
  elseif ev == "key" then
    self:onKeyEvent(p1)
  elseif ev == "char" then
    if type(p1) == "string" then
      local b = self.bindings[p1:lower()]
      if b then
        b.fn()
        self:wake()
      end
    end
  end
end

local function clampInt(n, lo, hi)
  return math.max(lo, math.min(hi, n))
end

-- Page and scroll are one state for the whole board: every target shows the same page and list
-- position (each lays it out at its own size, and a tap is tested against that target's own plan).
function Board:pageCount()
  local pages = self.m.pages
  return type(pages) == "table" and #pages or 0
end

function Board:setPage(index)
  local count = self:pageCount()
  if count < 2 then
    return
  end
  index = clampInt(index, 1, count)
  if index == clampInt(tonumber(self.view.page) or 1, 1, count) then
    return
  end
  self.view.page = index
  self.view.scroll = 0
  self:mark(false)
end

-- Moves the plan's list window up (-1) or down (1) by `rows` (default one screen). The new scroll
-- builds on view.scroll, not on the last drawn window, so keys pressed faster than the redraw add up.
-- Log lists count scroll back from the newest line, so up there means more scroll.
function Board:scrollList(plan, dir, rows)
  local l = plan and plan.list
  if not l then
    return
  end
  local n = l.last - l.first + 1
  local maxScroll = math.max(0, l.total - n)
  local cur = clampInt(tonumber(self.view.scroll) or 0, 0, maxScroll)
  local delta = (rows or n) * (l.kind == "log" and -dir or dir)
  local nextScroll = clampInt(cur + delta, 0, maxScroll)
  if nextScroll == cur and cur == self.view.scroll then
    return
  end
  self.view.scroll = nextScroll
  self:mark(false)
end

-- A tap (monitor_touch, or a click on the terminal) at x, y, tested against what the target drew.
function Board:tap(tg, x, y)
  local plan = tg.plan
  if type(x) ~= "number" or type(y) ~= "number" or not plan then
    return
  end
  if y == 1 then
    local title = plan.items[1]
    if title and title.kind == "title" and title.tappable and type(self.m.onTitle) == "function" then
      self.m.onTitle()
    end
    return
  end
  for _, item in ipairs(plan.items) do
    if item.kind == "tabs" then
      for _, box in ipairs(item.boxes) do
        if y == box.y and x >= box.x1 and x <= box.x2 then
          self:setPage(box.index)
          return
        end
      end
    elseif item.kind == "buttons" then
      for _, box in ipairs(item.boxes) do
        if y == box.y and x >= box.x1 and x <= box.x2 then
          self:press(box.index)
          return
        end
      end
    end
  end
  local l = plan.list
  if l and y >= l.y1 and y <= l.y2 then
    local top = (y - l.y1) * 2 < (l.y2 - l.y1 + 1)
    self:scrollList(plan, top and -1 or 1)
  end
end

-- Disarms the armed button (its timer is cancelled) and marks the board dirty.
function Board:disarm()
  if self.armTimer ~= nil then
    self.env.cancelTimer(self.armTimer)
    self.armTimer = nil
  end
  if self.view.armed ~= nil then
    self.view.armed = nil
    self:mark(false)
  end
end

-- Plays one note on the speaker attached to a side, when there is one. Returns whether there was a
-- speaker (a speaker that raises is ignored and still counts as played).
function Board:play(note)
  local speaker = targets.speaker(self.peripheral)
  if not speaker then
    return false
  end
  pcall(speaker.playNote, note[1], note[2], note[3])
  return true
end

-- One tap on button `index` (an index into model.buttons).
function Board:press(index)
  local buttons = self.m.buttons
  local btn = type(buttons) == "table" and buttons[index]
  if type(btn) ~= "table" then
    return
  end
  if btn.confirm and self.view.armed ~= index then
    -- First tap: this button is armed, any other one is not. The 3 s timer exists only from here.
    self:disarm()
    self.view.armed = index
    self.armTimer = self.env.startTimer(M.ARM_SECS)
    self.armDue = self.env.clock() + M.ARM_SECS
    self:mark(false)
    return
  end
  local wasArmed = self.view.armed == index
  self:disarm()
  if wasArmed and self.m.sound ~= false then
    self:play(M.CLICK)
  end
  self.view.flash = index
  self:mark(false)
  if type(btn.fn) == "function" then
    btn.fn()
    self:wake()
  end
end

-- Shows `text` for secs seconds (default TOAST_SECS) above the buttons. One toast at a time: a newer
-- one replaces the older one and its timer.
function Board:toast(text, secs)
  if type(text) ~= "string" or text == "" then
    error("board:toast needs a text (string)", 2)
  end
  if secs ~= nil and (type(secs) ~= "number" or secs ~= secs or secs <= 0) then
    error("board:toast: secs must be a positive number", 2)
  end
  if self.toastTimer ~= nil then
    self.env.cancelTimer(self.toastTimer)
  end
  self.view.toast = text
  self.toastTimer = self.env.startTimer(secs or M.TOAST_SECS)
  self.toastDue = self.env.clock() + (secs or M.TOAST_SECS)
  self:mark(false)
end

-- Starts or stops the error sound to match the model. Entering `error` (with sound on) plays the low
-- note, but only when ERROR_REPEAT seconds have passed since the last note, so a flapping error cannot
-- spam the speaker; the count of ERROR_MAX notes resets only after the board stayed out of error for a
-- full ERROR_REPEAT. Leaving error, or turning the sound off, stops the repeat.
function Board:syncSound()
  local want = self.m.state == "error" and self.m.sound ~= false
  if want and not self.errActive then
    self.errActive = true
    local now = self.env.clock()
    if self.leftError ~= nil and now - self.leftError >= M.ERROR_REPEAT then
      self.errPlays = 0
    end
    self.leftError = nil
    if self.lastNote == nil or now - self.lastNote >= M.ERROR_REPEAT then
      self:errorNote()
    elseif self.errPlays < M.ERROR_MAX and targets.speaker(self.peripheral) then
      -- Too soon for another note: the repeat continues on the old schedule.
      self.errTimer = self.env.startTimer(M.ERROR_REPEAT - (now - self.lastNote))
      self.errDue = now + M.ERROR_REPEAT - (now - self.lastNote)
    end
  elseif not want and self.errActive then
    self.errActive = false
    self.errPending = nil
    self.leftError = self.env.clock()
    if self.errTimer ~= nil then
      self.env.cancelTimer(self.errTimer)
      self.errTimer = nil
    end
  end
end

-- One alarm note; the next one is scheduled only while notes are left. Nothing without a speaker
-- (a speaker attached during an error starts the repeat with the next error; one detached stops it).
function Board:errorNote()
  if self.errPlays >= M.ERROR_MAX or not self:play(M.ALARM) then
    return
  end
  self.lastNote = self.env.clock()
  self.errPlays = self.errPlays + 1
  if self.errPlays < M.ERROR_MAX then
    self.errTimer = self.env.startTimer(M.ERROR_REPEAT)
    self.errDue = self.lastNote + M.ERROR_REPEAT
  end
end

-- The plan the keys scroll: the terminal's.
function Board:primaryPlan()
  for _, tg in ipairs(self.targets) do
    if tg.plan then
      return tg.plan
    end
  end
end

function Board:onKeyEvent(code)
  local b = self.bindings[code]
  if b then
    b.fn()
    self:wake()
    return
  end
  if code == keys.up then
    self:scrollList(self:primaryPlan(), -1, 1)
  elseif code == keys.down then
    self:scrollList(self:primaryPlan(), 1, 1)
  elseif code == keys.pageUp then
    self:scrollList(self:primaryPlan(), -1)
  elseif code == keys.pageDown then
    self:scrollList(self:primaryPlan(), 1)
  elseif code == keys.left or code == keys.right then
    local count = self:pageCount()
    if count >= 2 then
      local cur = clampInt(tonumber(self.view.page) or 1, 1, count)
      local step = code == keys.left and -1 or 1
      self:setPage((cur - 1 + step) % count + 1)
    end
  end
end

function Board:isSide(name)
  for _, side in ipairs(targets.SIDES) do
    if side == name then
      return true
    end
  end
  return false
end

function Board:loop()
  self:wake()
  while true do
    self:handle(self.env.pullEvent())
  end
end

return M
