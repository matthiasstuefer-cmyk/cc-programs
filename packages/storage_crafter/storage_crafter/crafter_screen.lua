-- The crafter's status board: maps what the turtle does for vault onto a ui_lib.board. This is the only
-- place crafter state becomes a board model. Every method is driven by a request or a reply, so an idle
-- crafter does no board work at all (no polling, no timers of its own).
--
--   local screen = require("storage_crafter.crafter_screen").new(board, { day = os.day, presence = p })
--                                          -- presence: a net_lib.presence, optional (nil: nothing is announced)
--   screen:ready(label)                    -- idle: state ok, "Waiting for jobs"
--   screen:request(sender, msg)            -- before crafter.handle: a craft makes the state busy
--   screen:reply(sender, msg, reply)       -- after it: last result, today's counters, toast, log, sample
--   screen:dropped(sender, text)           -- a computer that is not allowed (notice, bad)
--   screen:note(text)                      -- a message for Shaka (notice "Note", active)
--   screen:setPairing(cmd)                 -- the net_lib.command object: Allow / Deny while a pair request waits,
--                                          -- and an "Unpair all" button (armed by its first tap) while computers are paired
--   screen:pairChanged()                   -- a "net_lib_pair" event or an unpair: forget the unpair note, redraw
--
-- With a presence, every render also announces the same facts to the network: code "idle" / "crafting", text
-- "Idle" / "Crafting x<times>", and the Crafted count the screen tracks today. The board layer supplies the
-- state, notices and rows; set only compares and stores, so an idle crafter does no extra work.
--
-- Only craft requests change the screen; hello and inspect never do. Today's counters are display-only and
-- reset when the in-game day changes; they are not saved. Names go through text.prettyName and counts
-- through text.number, so nothing on the screen can read "nil".
local style = require("ui_lib.style")
local text = require("ui_lib.text")
local pair_prompt = require("ui_lib.pair_prompt")

local M = {}

M.IDLE = "Waiting for jobs"
M.LOG_EMPTY = "No jobs yet. Requests from vault show up here."
-- Notes kept at once: the newest ones, so a run of messages cannot fill the screen. Five: the installer's
-- two update lines (the program's and ui_lib's) and the usual start-up notes must all fit.
M.MAX_NOTES = 5

local HEADLINE_ROLE = { ok = "good", busy = "active", wait = "active", error = "bad", off = "text" }

local Screen = {}
Screen.__index = Screen

function M.new(board, opts)
  opts = opts or {}
  return setmetatable({
    board = board,
    presence = opts.presence,
    day = opts.day or os.day,
    state = "ok",
    ready_ = false,
    current = nil,    -- { times, sender } while a craft runs
    last = nil,       -- { text, role }
    jobs = 0,
    items = 0,
    today = nil,      -- the day the counters belong to
    dropped_ = nil,   -- { heading, text }
    notes = {},
    sampled = false,
    cmd = nil,        -- net_lib.command object, once setPairing was called
    unpairNote = nil, -- { text, role }: what "Unpair all" did, until the next pair event
    buttons_ = false, -- the board's current buttons (a list), for tests
  }, Screen)
end

local function isCraft(msg)
  return type(msg) == "table" and msg.type == "craft"
end

local function computer(sender)
  return "computer #" .. text.number(sender)
end

-- Starts a new day's counters when the in-game day changed.
function Screen:rollover()
  local today = self.day()
  if self.today ~= today then
    self.today = today
    self.jobs, self.items = 0, 0
  end
end

-- What the network sees: the same state the rows show, in the shared status vocabulary.
function Screen:announce()
  local p = self.presence
  if not p then
    return
  end
  local cur = self.current
  p:set({
    code = cur and "crafting" or "idle",
    text = cur and ("Crafting x" .. text.number(cur.times)) or "Idle",
    values = { { label = "Crafted", value = self.items } },
  })
end

function Screen:render()
  if not self.ready_ then
    return
  end
  self:rollover()
  self:announce()
  local rows
  if self.current then
    rows = {
      { "Crafting", "x" .. text.number(self.current.times), "active" },
      { "For", computer(self.current.sender) },
    }
  else
    rows = { { "Now", M.IDLE } }
  end
  local last = self.last
  rows[#rows + 1] = { "Last", last and last.text or "none", last and last.role or nil }
  rows[#rows + 1] = { "Today", text.number(self.jobs) .. " jobs  " .. text.number(self.items) .. " items" }
  if self.sampled then -- an empty sparkline would draw as a flat bar
    rows[#rows + 1] = { label = "Crafted", spark = "crafted" }
  end
  local notices = {}
  -- A waiting pair request is the newest notice (added last); the layout keeps the action row (Allow / Deny)
  -- ahead of notices, so older ones fold behind the more-marker.
  local pending = self.cmd and self.cmd:pending()
  if self.dropped_ then
    notices[#notices + 1] = { heading = self.dropped_.heading, text = self.dropped_.text, role = "bad" }
  end
  for _, note in ipairs(self.notes) do
    notices[#notices + 1] = { heading = "Note", text = note, role = "active" }
  end
  if self.unpairNote then
    notices[#notices + 1] = { heading = "Unpair", text = self.unpairNote.text, role = self.unpairNote.role }
  end
  if pending then
    notices[#notices + 1] = { heading = "Pair request", text = pair_prompt.heading(pending), role = "focus" }
  end
  self.buttons_ = self:pairButtons()
  self.board:set({
    state = self.state,
    headline = style.STATES[self.state].badge,
    headlineRole = HEADLINE_ROLE[self.state],
    pages = {
      { name = "Status", rows = rows },
      { name = "Log", log = { empty = M.LOG_EMPTY } },
    },
    notices = #notices > 0 and notices or false,
    buttons = self.buttons_,
  })
end

-- Allow / Deny while a request waits; "Unpair all" (a confirm button) while computers are paired.
function Screen:pairButtons()
  local cmd = self.cmd
  if not cmd then
    return false
  end
  local buttons = pair_prompt.boardButtons(cmd) or {}
  if #cmd.trust:list() > 0 then
    buttons[#buttons + 1] = { label = "Unpair all", role = "bad", confirm = true, fn = function()
      -- The live count: the list may have changed since the button was drawn.
      local before = #cmd.trust:list()
      local ok, why = cmd:unpairAll()
      if ok then
        self.unpairNote = { text = "Unpaired " .. text.number(before) .. " computer(s).", role = "active" }
      else
        self.unpairNote = { text = "Could not unpair: " .. text.clean(tostring(why)) .. ". " .. text.number(#cmd.trust:list())
          .. " computer(s) still command this turtle.", role = "bad" }
      end
      self:render()
    end }
  end
  return #buttons > 0 and buttons or false
end

function Screen:setPairing(cmd)
  self.cmd = cmd
  self:render()
end

function Screen:pairChanged()
  self.unpairNote = nil
  self:render()
end

-- The program is up and listening: the idle screen.
function Screen:ready(label)
  self.ready_ = true
  self.label = label
  self.state = "ok"
  self:render()
end

function Screen:request(sender, msg)
  if not isCraft(msg) then
    return
  end
  self.state = "busy"
  self.current = { times = msg.times, sender = sender }
  self:render()
end

function Screen:reply(sender, msg, reply)
  if not isCraft(msg) then
    return
  end
  self:rollover()
  local b = self.board
  self.state = "ok"
  self.current = nil
  local crafted = type(reply) == "table" and tonumber(reply.crafted) or 0
  if type(reply) == "table" and reply.ok and crafted > 0 then
    local slot = type(reply.slots) == "table" and reply.slots[16] or nil
    local name = (type(slot) == "table" and type(slot.name) == "string") and text.prettyName(slot.name) or "items"
    local summary = "crafted " .. text.number(crafted) .. " " .. name
    self.last = { text = summary, role = "good" }
    self.jobs = self.jobs + 1
    self.items = self.items + crafted
    self.dropped_ = nil
    b:sample("crafted", crafted)
    self.sampled = true
    b:toast("Crafted " .. text.number(crafted) .. " " .. name)
    b:log(summary .. " for " .. computer(sender))
  else
    local err = type(reply) == "table" and reply.err or nil
    if err == nil then
      err = (type(reply) == "table" and reply.ok) and "nothing crafted" or "no answer"
    end
    local summary = "failed: " .. text.clean(tostring(err))
    self.last = { text = summary, role = "bad" }
    b:log(summary .. " for " .. computer(sender))
  end
  self:render()
end

function Screen:dropped(sender, message)
  self.dropped_ = { heading = "Ignored " .. computer(sender), text = message }
  self:render()
end

function Screen:note(message)
  message = text.clean(tostring(message))
  for _, existing in ipairs(self.notes) do
    if existing == message then
      return
    end
  end
  self.notes[#self.notes + 1] = message
  while #self.notes > M.MAX_NOTES do
    table.remove(self.notes, 1)
  end
  self:render()
end

return M
