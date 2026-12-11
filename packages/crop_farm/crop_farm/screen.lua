-- crop_farm.screen: the local status board. The service shows a View (see crop_farm.service) and this module
-- words it: the state badge, one status line on top, a few compact rows, up to four distinct notices (the
-- current blocker newest, so it survives the board's height limit) and the Retry, Recover and Pause/Resume
-- buttons and keys. Every name goes through ui_lib.text.prettyName before it reaches a sentence; no colour
-- is named here, only roles. Pressing a button or key only queues a local intent (queueAction): nothing in
-- this module touches the turtle or the saved state. An optional net_lib presence (duck-typed, only set) gets the
-- view's code and values before each model, so the board feed and the code reach the network together; its failures are
-- caught: the local screen never depends on the network.
--
--   screen.new(board, updateLines, queueAction, presence?) -> Screen
--   Screen:show(view)                 sets the board's model when it really changed
--   screen.model(view, updateLines, actions, past?) -> BoardPatch   (pure)
--   screen.values(view) -> list       the packet values of a presence: { label, value } for the crop, fuel and seeds
--   screen.code(view) -> string       the one code of the view: the blocker's, else the phase's; always a bounded
--                                     snake_case name net_lib accepts (anything else is "unknown")
--   queueAction(action, token?)       action is retry | recover | pause | resume; a Recover carries the serial
--                                     of the confirmation prompt that was drawn (view.detail.blocker.detail.confirm)
local text = require("ui_lib.text")

local M = {}

M.MAX_NOTICES = 4

local pretty = text.prettyName

local STATE_ROLE = { ok = "text", busy = "text", wait = "active", error = "bad", off = "hint" }
local NOTICE_ROLE = { wait = "active", error = "bad", notice = "active" }
local STATES = { ok = true, busy = true, wait = true, error = true, off = true }

-- Blockers that belong to the dock (the others belong to a plot or the way to it).
local DOCK = {
  delivery_full = true, no_delivery = true, collector_full = true, no_collector = true, seed_source = true,
  input_cleanup = true, delivery_unconfirmed = true, transfer_unreconciled = true, unreadable_slot = true,
  stale_slot = true, dock_marker = true, dock_unverified = true, dock_unqualified = true, not_at_dock = true,
  config_changed = true,
}

local function plot(view)
  if type(view.row) == "number" and type(view.column) == "number" then
    return "row " .. view.row .. ", column " .. view.column
  end
  return nil
end

-- Where a blocker is, for the first words of its notice. The service says where the turtle is (view.at =
-- "dock"); the saved plot stays as the Plot row, never the place of a dock problem.
local function place(code, view)
  local p = plot(view)
  if DOCK[code] or view.at == "dock" then
    return "At the dock" -- the waiting plot is the Plot row
  end
  if code == "route_blocked" then return p and ("On the way to " .. p) or "On the route" end
  if p then return "At " .. p end
  return "At the dock"
end

local function name(id)
  if type(id) ~= "string" or id == "" then return "an unknown block" end
  -- A long display name must not take the room of the buttons.
  return text.clip(pretty(id), 20)
end

local function short(s)
  s = tostring(s)
  if #s > 60 then s = s:sub(1, 59) .. "~" end
  return text.clean(s)
end

-- code -> function(detail, view) -> heading, sentence (the sentence follows the place and a colon).
local WORDS = {}

WORDS.delivery_full = function(d)
  local left = type(d.id) == "string" and ("; " .. name(d.id) .. " stays aboard") or ""
  return "Delivery chest full", "the delivery chest is full" .. left .. ". Empty it."
end
WORDS.no_delivery = function()
  return "No delivery chest", "no chest below the turtle. Put a chest or barrel under the dock cell."
end
WORDS.collector_full = function()
  return "Collector full", "the collector behind the dock is full. Empty it."
end
WORDS.no_collector = function()
  return "No collector", "no chest behind the dock. Place one, or set collector to none."
end
WORDS.inventory_full = function()
  return "Inventory full", "no room for the harvest. Empty the turtle's slots."
end
WORDS.need_fuel = function(d)
  local cause = ({ none = "slot 16 is empty", wrong_item = "slot 16 holds no fuel", refused = "the fuel was refused" })[d.cause]
  local have = type(d.have) == "number" and ("fuel " .. d.have) or "fuel is short"
  local need = type(d.need) == "number" and (", needs " .. d.need) or ""
  return "Fuel needed", have .. need .. (cause and ("; " .. cause) or "") .. ". Put coal or charcoal in slot 16."
end
WORDS.out_of_seed = function()
  return "Out of seed", "no planting item. Put it in the turtle or the seed chest."
end
WORDS.route_blocked = function(d)
  local why
  if d.cause == "block" then why = name(d.id) .. " is in the way. Clear it"
  elseif d.cause == "move_failed" then why = "a move failed" .. (type(d.reason) == "string" and (" (" .. short(d.reason) .. ")") or "")
  else why = "the cell ahead cannot be read" end
  return "Route blocked", why .. ". Retrying."
end
WORDS.dig_failed = function(d)
  local layer = type(d.layer) == "string" and (" the " .. short(d.layer) .. " layer") or ""
  return "Dig failed", "could not cut" .. layer .. ". Check the tool and the plot."
end
WORDS.plant_failed = function(d)
  local why = ({
    refused = "planting was refused. Check the soil for trampling and the cell for blocks.",
    unconfirmed = "the planted crop did not show. Check the plot.",
    stale_item = "the planting item in hand changed. Check the pack.",
  })[d.cause] or "planting failed. Check the plot."
  return "Cannot plant", why
end
WORDS.site_blocked = function(d)
  local found = type(d.found) == "string" and name(d.found) or nil
  local why
  if d.cause == "foreign" and found then why = found .. " is not the crop"
  elseif d.cause == "invalid" then why = "the crop has an unsupported state"
  elseif found then why = "found " .. found
  else why = "an unexpected block" end
  return "Plot left as it is", why .. ". It was left untouched."
end
WORDS.seed_source = function(d)
  local why = ({
    unqualified = "seed supply is not qualified in this pack",
    no_source = "no seed chest behind the dock",
    no_slot = "no free slot for seed",
    source_changed = "the seed chest changed",
  })[d.cause] or "the seed chest cannot give seed"
  return "Seed chest", why .. "."
end
WORDS.core_unsettled = function()
  return "Core call unsettled", "the Weak core's last call is not settled yet. Waiting."
end
WORDS.core_unread = WORDS.core_unsettled
WORDS.stale_slot = function()
  return "Slot changed", "a pack slot changed during delivery. Retrying."
end
WORDS.action_busy = function()
  return "Action pending", "an earlier action is unfinished. Retrying."
end
WORDS.pose_unknown = function(d)
  local n = type(d.candidates) == "table" and #d.candidates or 0
  local count = n > 0 and (n .. " possible spots. ") or ""
  return "Position unknown", count .. "Press Recover: F3 reading or re-anchor."
end
WORDS.pending_recovery = WORDS.pose_unknown
WORDS.pose_mismatch = function()
  return "Position not recognized", "that F3 reading is neither possible position. Check x, y, z and facing, then press Recover."
end
WORDS.bad_pose = function()
  return "Bad F3 reading", "x, y, z must be whole numbers and the facing one of the four directions. Press Recover."
end
WORDS.not_at_dock = function()
  return "Not at the dock", "re-anchoring needs the turtle on the dock cell facing the first station."
end
WORDS.save_failed = function()
  return "Could not save", "the state file cannot be written, so nothing moves. Fix the disk, then press Retry."
end
WORDS.bad_state = function(d)
  local why = type(d.why) == "string" and (" (" .. short(d.why) .. ")") or ""
  return "Saved state problem", "the saved state does not hold together" .. why .. ". Press Retry; the files are kept."
end
WORDS.dock_marker = function(d, view)
  return "Dock marker missing", "the block left of the dock is " .. (type(d.found) == "string" and name(d.found) or "not the marker")
    .. ". Fix it, then press Retry."
end
WORDS.dock_unverified = function()
  return "Dock not verified", "the marker has not been checked yet. Press Retry."
end
WORDS.dock_unqualified = function(d)
  return "Dock not qualified", "this pack has no verified record for " .. short(d.what or "the dock") .. ". Nothing was touched."
end
WORDS.profile_unqualified = function(d)
  return "Crop not qualified", "this pack has no verified record for " .. short(d.what or "this crop") .. ". Nothing was touched."
end
WORDS.fuel_cap = function(d)
  return "Fuel cap", "the route needs " .. tostring(d.floor) .. " fuel but the tank holds " .. tostring(d.limit) .. ". Shorten the field."
end
WORDS.input_cleanup = function(d)
  local what = type(d.id) == "string" and name(d.id) or "an item"
  local slot = type(d.slot) == "number" and (" in slot " .. d.slot) or ""
  return "Unexpected items aboard", what .. " arrived" .. slot .. ". Remove it, then press Recover to read the slots again."
end
local function receipt(heading, subject)
  return function(d)
    local what = type(d.id) == "string" and name(d.id) or "the cargo"
    if d.confirm ~= nil then
      return heading, "check chest and ground for " .. what .. ", then press Recover to clear receipt " .. tostring(d.confirm) .. "."
    end
    return heading, subject(what) .. " Check chest and ground, then press Recover."
  end
end
WORDS.delivery_unconfirmed = receipt("Delivery unconfirmed", function(what)
  return what .. " left the turtle but the chest did not grow."
end)
WORDS.transfer_unreconciled = receipt("Transfer unconfirmed", function()
  return "a transfer cannot be matched to the pack."
end)
WORDS.unreadable_slot = function()
  return "Slot unreadable", "a pack slot cannot be read. Check the pack, then press Recover."
end
WORDS.repair_pending = function()
  return "Repair waiting", "a repair for another plot is still saved. Press Retry."
end
WORDS.config_changed = function()
  return "Config changed", "the saved work is finished. Run crop_farm reconfigure for the new crop or size."
end
WORDS.paused = function()
  return "Paused", "paused on purpose."
end

-- The notice of a blocker: { key, heading, text, role }, or nil.
local function blockerNotice(view)
  local b = view.detail and view.detail.blocker
  if type(b) ~= "table" then return nil end
  local code = tostring(b.code)
  local d = type(b.detail) == "table" and b.detail or {}
  local words = WORDS[code]
  local heading, sentence
  if words then
    heading, sentence = words(d, view)
  else
    heading, sentence = pretty(code), "Press Retry, or Recover when the screen says so."
  end
  local body = place(code, view) .. ": " .. sentence
  return { heading = heading, text = body, role = NOTICE_ROLE[b.kind] or "active" }
end

local function noGrowthNotice(view)
  if view.detail and view.detail.noGrowth then
    return { heading = "No growth lately", role = "focus",
      text = "No mature crop in 30 minutes of passes. Check the growing conditions and that a player is nearby." }
  end
  return nil
end

local function key(n) return n.heading .. "\0" .. (n.text or "") end

-- The notice that stands for the view's current cause (a blocker, else an observation), or nil.
function M.current(view)
  return blockerNotice(view) or noGrowthNotice(view)
end

-- net_lib's code rule (net_lib.message.isName), kept here so the screen needs no library.
local MAX_CODE = 32

local function codeName(v)
  if type(v) ~= "string" or #v == 0 or #v > MAX_CODE or not v:find("^[%a_][%w_]*$") then return nil end
  return v
end

function M.code(view)
  local b = type(view) == "table" and type(view.detail) == "table" and view.detail.blocker
  if type(b) == "table" and b.code ~= nil then return codeName(b.code) or "unknown" end
  return type(view) == "table" and codeName(view.code) or "unknown"
end

local BUSY = {
  dock = "Checking the dock", outbound = "Walking out", visit = "Working", returning = "Returning to the dock",
  deliver = "Delivering at the dock",
}

local function statusText(view)
  local p = plot(view)
  local phase, code = view.phase, M.code(view)
  if phase == "ok" then
    return "Waiting for the next pass"
  elseif phase == "busy" then
    if view.code == "site_blocked" then return "Plot left as it is" .. (p and (": " .. p) or "") end
    local base = BUSY[view.code] or "Working"
    if p and (view.code == "outbound" or view.code == "visit") then
      return (view.code == "outbound" and "Walking to " or "Working ") .. p
    end
    return base
  elseif phase == "off" then
    return "Paused" .. (p and (" at " .. p) or "")
  end
  local n = blockerNotice(view)
  local heading = n and n.heading or pretty(code)
  if p and not DOCK[code] then return heading .. " (" .. p .. ")" end
  return heading
end

local function when(ms)
  if type(ms) ~= "number" then return "-" end
  local ok, s = pcall(os.date, "!%H:%M", math.floor(ms / 1000))
  return (ok and type(s) == "string") and (s .. " UTC") or "-"
end

local CORES = { weak = "Weak", endCore = "End", husbandry = "Husb." }

-- One row per core (labels fit the field column of the 26-column board), family in the field column and its status in the value column, so the status is never cut
-- off on the smallest board. Disabled (the server switched it off) wins over every other status.
local function coreRows(cores)
  local rows = {}
  for _, family in ipairs({ "weak", "endCore", "husbandry" }) do
    local primary = type(cores) == "table" and cores[family]
    if primary then
      local status = "In use"
      if type(cores.disabled) == "table" and cores.disabled[family] then
        status = "Disabled"
      elseif type(primary) == "string" and primary:find("^overpowered") then
        status = "Not driven"
      elseif family ~= "weak" then
        status = "Shown only"
      end
      rows[#rows + 1] = { CORES[family], status }
    end
  end
  if #rows == 0 then rows[1] = { "Cores", "none" } end
  return rows
end

-- The fields as one scrollable table: on the smallest board the body has a row or two, and Up/Down (or a tap on the
-- list) reaches every field; a taller board shows them all. The board's own rows stay unused: a body row would push
-- the table off that board, and the drawn screen must not depend on the network channel.
local function fields(view)
  local out = { { "Crop", pretty(tostring(view.crop or "unknown")) } }
  local p = plot(view)
  if p then out[#out + 1] = { "Plot", p } end
  -- The pass times come early: they are what an idle board is for.
  out[#out + 1] = { "Next", when(view.nextPassMs) }
  out[#out + 1] = { "Last", when(view.lastPassMs) }
  if view.fuel ~= nil then
    local fuel = view.fuel == "unlimited" and "unlimited" or tostring(view.fuel)
    if view.floor ~= nil and view.fuel ~= "unlimited" then fuel = fuel .. " (floor " .. tostring(view.floor) .. ")" end
    out[#out + 1] = { "Fuel", fuel }
  end
  if view.seeds ~= nil then out[#out + 1] = { "Seeds", tostring(view.seeds) } end
  for _, row in ipairs(coreRows(view.cores)) do out[#out + 1] = row end
  return { columns = { { name = "Field", share = 1 }, { name = "Now", share = 2 } }, items = out }
end

-- The newest MAX_NOTICES distinct notices, oldest first, `current` last. A notice that appears again keeps
-- only its newest place.
local function compose(updates, past, current)
  local list = {}
  for _, group in ipairs({ updates, past }) do
    for _, n in ipairs(group) do list[#list + 1] = n end
  end
  if current then list[#list + 1] = current end
  local seen, out = {}, {}
  for i = #list, 1, -1 do
    local k = key(list[i])
    if not seen[k] and #out < M.MAX_NOTICES then
      seen[k] = true
      out[#out + 1] = list[i]
    end
  end
  local ordered = {}
  for i = #out, 1, -1 do ordered[#ordered + 1] = out[i] end
  return ordered
end

local function updateNotices(lines)
  local out = {}
  for _, line in ipairs(lines or {}) do
    out[#out + 1] = { heading = text.clean(tostring(line)), role = "focus" }
  end
  return out
end

-- The values a presence announces (net_lib wants finite numbers or strings), from the same view as the table: the crop,
-- then fuel and seeds when known. They go to the presence directly, so the drawn board is the same with or without it.
local function finite(n) return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge end

function M.values(view)
  local out = { { label = "Crop", value = pretty(tostring(view.crop or "unknown")) } }
  if finite(view.fuel) or view.fuel == "unlimited" then out[#out + 1] = { label = "Fuel", value = view.fuel } end
  if finite(view.seeds) then out[#out + 1] = { label = "Seeds", value = view.seeds } end
  return out
end

-- The board patch for a view. actions = { retry, recover, pause, resume } (functions); past = earlier
-- notices (oldest first) that are no longer the current cause (shown only while there is none).
function M.model(view, updateLines, actions, past)
  if type(view) ~= "table" or not STATES[view.phase] then error("screen.model: needs a view with a phase", 2) end
  actions = actions or {}
  local buttons = {
    { label = "Retry", role = "good", fn = actions.retry or function() end },
    { label = "Recover", role = "bad", fn = actions.recover or function() end },
  }
  if view.paused then
    buttons[3] = { label = "Resume", role = "good", fn = actions.resume or function() end }
  else
    buttons[3] = { label = "Pause", role = "active", fn = actions.pause or function() end }
  end
  local tbl = fields(view)
  return {
    state = view.phase,
    -- The status sentence is also the title's action: net_lib's projection reads it as the packet's text.
    action = statusText(view),
    -- A current blocker's heading is the status: a second line would take the room of the buttons.
    status = (M.current(view) == nil or view.phase == "busy") and { text = statusText(view), role = STATE_ROLE[view.phase] } or false,
    table = tbl,
    -- A current cause is the one priority notice: nothing else may take the room of its text or of the buttons.
    -- The updates and earlier causes come back when it ends.
    notices = M.current(view) and { M.current(view) } or compose(updateNotices(updateLines), past or {}, nil),
    priorityNotices = true,
    buttons = buttons,
  }
end

local Screen = {}
Screen.__index = Screen

-- board: the program's ui_lib board; its key bindings are made here (so a board reset needs a new Screen).
function M.new(board, updateLines, queueAction, presence)
  if type(board) ~= "table" or type(board.set) ~= "function" or type(board.onKey) ~= "function" then
    error("screen.new: needs a board", 2)
  end
  if type(queueAction) ~= "function" then error("screen.new: needs queueAction", 2) end
  local self = setmetatable({ board = board, lines = updateLines or {}, queue = queueAction, presence = presence, past = {},
    setAt = 0, drawn = nil }, Screen)
  self.actions = {
    retry = function() queueAction("retry") end,
    recover = function() queueAction("recover", self:serial()) end,
    pause = function() queueAction("pause") end,
    resume = function() queueAction("resume") end,
  }
  board:onKey("r", self.actions.retry, "R retry")
  board:onKey("c", self.actions.recover, "C recover")
  board:onKey("p", function()
    if self.view and self.view.paused then self.actions.resume() else self.actions.pause() end
  end, "P pause")
  return self
end

local function serialOf(view)
  local b = view and view.detail and view.detail.blocker
  return type(b) == "table" and type(b.detail) == "table" and b.detail.confirm or nil
end

-- True when the terminal kept its first (priority) notice whole at its last draw: the layout
-- plan is the one source of what was visible.
local function noticeWhole(board)
  -- The key is pressed at the turtle's own terminal (the first target): its layout decides what was visible,
  -- never an attached monitor.
  local target = (board.targets or {})[1]
  local plan = target and target.plan
  if type(plan) ~= "table" or plan.narrow or plan.noticeCut or type(plan.items) ~= "table" then return false end
  for _, item in ipairs(plan.items) do
    if item.kind == "notice_heading" and item.index == 1 then return true end
  end
  return false
end

-- The serial of the confirmation prompt that was really seen (nil: none): drawn after it was set, and its
-- notice kept whole by the layout. A model set but not yet drawn, or a notice the screen was too small
-- for, does not count: a press then cannot clear a receipt the operator never read.
function Screen:serial()
  if self.board.draws ~= nil and self.board.draws > self.setAt then
    self.drawn = noticeWhole(self.board) and self.next or nil
    self.setAt = self.board.draws
  end
  return self.drawn
end

function Screen:show(view)
  if type(view) ~= "table" then error("screen: needs a view", 2) end
  local now = M.current(view)
  local was = self.now
  if was and (not now or key(now) ~= key(was)) then
    -- The cause ended or changed: it stays on the screen as an earlier notice.
    local old = { heading = was.heading, text = was.text, role = "hint" }
    local kept = {}
    for _, n in ipairs(self.past) do
      if key(n) ~= key(old) then kept[#kept + 1] = n end
    end
    kept[#kept + 1] = old
    while #kept > M.MAX_NOTICES do table.remove(kept, 1) end
    self.past = kept
  end
  self.now = now
  self.view = view
  self:serial() -- settles what the previous model showed before this one replaces it
  self.next = serialOf(view)
  self.setAt = self.board.draws or 0
  local model = M.model(view, self.lines, self.actions, self.past)
  local p = self.presence
  if p then pcall(p.set, p, { code = M.code(view), values = M.values(view) }) end
  self.board:set(model)
end

return M
