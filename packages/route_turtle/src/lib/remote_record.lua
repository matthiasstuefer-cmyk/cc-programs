-- Pocket remote, Record screen: drive the turtle and teach it by demonstration.
--
-- Keys (letters act on char events, so a key never acts twice):
--   W forward, S back, A turn left, D turn right, Space up, Left Shift down,
--   Backspace undo, P mark place, E end pattern, 1-9 actions (take, drop, redstone, wait,
--   dig, place, use, attack, equip), 0 more (craft and inventory, shapes),
--   O observe front/up/down and use a "like now" condition, M mark the stretch start,
--   R repeat the stretch, I make the stretch conditional, B blueprint start/end,
--   Q stop recording, Tab leave (the turtle keeps recording).
-- Recording lives in the turtle's RAM: a not_recording refusal means it rebooted, so the
-- screen tells the player and starts a fresh recording. The pocket keeps its own copy of
-- what was recorded (kinds only) to know where the stretch starts and whether it ends
-- with a move ("repeat with a shift").
local compose = require("src.lib.remote_compose")
local forms = require("src.lib.remote_forms")
local remote_app = require("src.lib.remote_app")
local route_cond = require("src.lib.route_cond")
local route_util = require("src.lib.route_util")
local route_library = require("src.lib.route_library")

local M = {}
M.ACTIONS = { "take", "drop", "redstone", "wait", "dig", "place", "use", "attack", "equip" }
M.MORE = {
  { label = "Craft and inventory", forms = { "craft", "select", "transfer", "keepFree", "dumpExcept", "refuel", "note" } },
  { label = "Shapes", forms = { "digBox", "buildBox", "followVein" } },
}
M.WAITS = { "waitTime", "waitRedstone", "waitUntil" }
M.MAX_SUGGESTIONS = 24

local MOVE_CHARS = { w = "forward", s = "back", a = "turnLeft", d = "turnRight", [" "] = "up" }
local UI_CHARS = { p = "place", e = "end", ["0"] = "more", o = "observe", r = "repeat", i = "if", b = "blueprint", q = "stop" }
-- Every key the Record screen uses, once each (tests check there are no duplicates).
M.KEY_LIST = { "w", "s", "a", "d", "space", "leftShift", "backspace", "p", "e", "1", "2", "3", "4", "5", "6", "7", "8", "9",
  "0", "o", "m", "r", "i", "b", "q", "tab" }

local str = remote_app.str

-- The command for a key event, or nil: { send = msgType, op? } or { ui = name, action? }.
-- held: the key event's repeat flag; a held Backspace or Left Shift does nothing, so holding
-- a key never undoes or descends again and again.
function M.command(ev, p1, held)
  if ev == "char" then
    local ch = tostring(p1):lower()
    if MOVE_CHARS[ch] then
      return { send = "rec_move", op = MOVE_CHARS[ch] }
    elseif ch == "m" then
      return { send = "rec_mark_start" }
    end
    local n = tonumber(ch)
    if n and n >= 1 and n <= 9 and ch:match("^%d$") then
      return { ui = "action", action = M.ACTIONS[n] }
    end
    if UI_CHARS[ch] then
      return { ui = UI_CHARS[ch] }
    end
  elseif ev == "key" and held ~= true then
    if p1 == keys.leftShift then
      return { send = "rec_move", op = "down" }
    elseif p1 == keys.backspace then
      return { send = "rec_undo" }
    end
  end
  return nil
end

-- Moves for the Recover screen share the drive keys.
function M.moveOp(ev, p1, held)
  local c = M.command(ev, p1, held)
  return c and c.send == "rec_move" and c.op or nil
end

-- Suggestions from rec_observe, cleaned: { { label, cond } } with valid conditions only.
function M.cleanSuggestions(list)
  local out = {}
  for _, s in ipairs(type(list) == "table" and list or {}) do
    if #out >= M.MAX_SUGGESTIONS then
      break
    end
    if type(s) == "table" and str(s.label) and route_cond.validate(s.cond) then
      out[#out + 1] = { label = str(s.label), cond = route_util.copy(s.cond) }
    end
  end
  return out
end

local Rec = {}
Rec.__index = Rec

local function blankState()
  return { kinds = {}, mark = nil, bp = false, place = nil, pose = nil, inspect = nil }
end

function Rec:say(text)
  self.last = str(text, remote_app.MAX_DETAIL) or ""
end

-- Starts (or rejoins) the turtle's recording. True when recording.
function Rec:start()
  local data, err = self.app:call(self.tid, "rec_start", {}, remote_app.SLOW)
  if not data then
    self.app.ui:notice("Record", { "Cannot record:", err }, colours.red)
    return false
  end
  self.s = blankState()
  self.s.pose = remote_app.pose(data.pose)
  self.s.place = route_util.validName(data.place) and data.place or nil
  local n = route_util.isInt(data.steps) and data.steps or 0
  for i = 1, math.min(n, 500) do
    self.s.kinds[i] = { kind = "?" }
  end
  self:say(n > 0 and ("Rejoined: " .. n .. " steps") or "Recording")
  return true
end

-- The turtle rebooted and lost the recording (RAM only): tell the player, start anew.
-- A failed restart leaves the Record screen (self.quit).
function Rec:lost()
  self.app.ui:notice("Record", { "The turtle restarted and lost the recording.",
    "Places, patterns and jobs saved before are kept. Starting a new recording." }, colours.red)
  if not self:start() then
    self.quit = true
  end
end

-- Sends a rec_* command. Returns data, or nil after telling the player (and restarting
-- the recording when the turtle lost it).
function Rec:send(msgType, body)
  local data, err, code, refusal = self.app:call(self.tid, msgType, body or {}, remote_app.SLOW)
  if data then
    self.s.pose = remote_app.pose(data.pose) or self.s.pose
    return data
  end
  if code == "not_recording" then
    if msgType == "rec_stop" then
      return { stopped = true, lost = true } -- nothing to stop: never start a new recording
    end
    self:lost()
    return nil
  end
  self.s.pose = remote_app.pose(refusal and refusal.pose) or self.s.pose
  self:inspect(refusal and refusal.inspect)
  self:say(err)
  return nil
end

function Rec:inspect(t)
  if type(t) == "table" then
    self.s.inspect = { front = str(t.front, 24), up = str(t.up, 24), down = str(t.down, 24) }
  end
end

function Rec:push(kind, extra)
  local e = extra or {}
  e.kind = kind
  self.s.kinds[#self.s.kinds + 1] = e
end

-- Replaces the entries since the mark by one block (what the turtle did).
function Rec:wrapStretch()
  local s = self.s
  local inner = {}
  for i = s.mark, #s.kinds do
    inner[#inner + 1] = s.kinds[i]
  end
  for i = #s.kinds, s.mark, -1 do
    s.kinds[i] = nil
  end
  self:push("block", { inner = inner })
  s.mark = nil
end

function Rec:endsWithMove()
  local last = self.s.kinds[#self.s.kinds]
  return self.s.mark ~= nil and #self.s.kinds >= self.s.mark and last and last.kind == "move", last
end

-- Screen -------------------------------------------------------------------------------------

function Rec:draw()
  local ui, s = self.app.ui, self.s
  ui:clear()
  ui:header("Record: " .. self.app:label(self.tid))
  local lines = {
    s.pose and ("Pose " .. remote_app.poseText(s.pose)) or "Pose: ?",
    "Place " .. (s.place or "-") .. "  Steps " .. #s.kinds,
    "Mark " .. (s.mark and ("at " .. s.mark) or "-") .. (s.bp and "  Blueprint on" or ""),
  }
  if s.inspect then
    lines[#lines + 1] = "F " .. compose.short(s.inspect.front or "?") .. " U " .. compose.short(s.inspect.up or "?")
      .. " D " .. compose.short(s.inspect.down or "?")
  end
  lines[#lines + 1] = "> " .. (self.last or "")
  lines[#lines + 1] = "WASD move Spc/Shift up/dn"
  lines[#lines + 1] = "Bksp undo P place E end"
  lines[#lines + 1] = "1-9 act 0 more O look"
  lines[#lines + 1] = "M mark R rep I if B bprint"
  lines[#lines + 1] = "Shift+key also moves down"
  ui:message(lines, nil, 2)
  ui:footer("Q stop  Tab leave")
end

-- Actions ------------------------------------------------------------------------------------

function Rec:runForm(id)
  local step
  if id == "craft" then
    -- The turtle reads the recipe from its own grid slots: only the count is asked.
    local ok, n = forms.field(self.app, self.tid, { key = "count", type = "int", min = 1,
      max = route_library.MAX_STACK, label = "Crafts (recipe: the turtle's grid)" })
    step = ok and n and { k = "craft", count = n } or nil
  else
    step = forms.step(self.app, self.tid, id)
  end
  if not step then
    return
  end
  if step.k == "wait" then
    local cond, timeout = compose.recWait(step)
    if self:send("rec_wait", { cond = cond, timeout = timeout }) then
      self:push("block")
      self:say("Added " .. compose.describeStep(step))
    end
    return
  end
  local data = self:send("rec_action", { step = step })
  if data then
    self:push("action")
    self:say("Did " .. compose.describeStep(type(data.step) == "table" and data.step or step))
  end
end

function Rec:action(name)
  if name == "wait" then
    local labels = {}
    for i, id in ipairs(M.WAITS) do
      labels[i] = compose.step(id).label
    end
    local i = self.app.ui:menu("Wait", labels)
    if i then
      self:runForm(M.WAITS[i])
    end
    return
  end
  self:runForm(name)
end

function Rec:more()
  local ui = self.app.ui
  local groups = {}
  for i, g in ipairs(M.MORE) do
    groups[i] = g.label
  end
  local gi = ui:menu("More actions", groups)
  if not gi then
    return
  end
  local ids, labels = M.MORE[gi].forms, {}
  for i, id in ipairs(ids) do
    labels[i] = compose.step(id).label
  end
  local i = ui:menu(M.MORE[gi].label, labels)
  if i then
    self:runForm(ids[i])
  end
end

function Rec:undo()
  local data = self:send("rec_undo")
  if not data then
    return
  end
  local e = table.remove(self.s.kinds)
  if data.undone == "move" then
    self:inspect(data.inspect)
    self:say("Undid " .. (str(data.op) or "move"))
  elseif data.undone == "action" then
    self:say("Removed the action; the world is unchanged")
  else
    for _, inner in ipairs(e and e.inner or {}) do
      self.s.kinds[#self.s.kinds + 1] = inner
    end
    self:say("Unwrapped " .. (str(data.undone) or "block"))
  end
  if self.s.mark and self.s.mark > #self.s.kinds + 1 then
    self.s.mark = nil
  end
end

local function askName(app, label)
  return app.ui:prompt(label, function(t)
    local ok, v = compose.parse({ type = "name" }, t)
    return ok, not ok and v or nil
  end)
end

function Rec:markPlace()
  local ui = self.app.ui
  if #self.s.kinds > 0 and not ui:confirm("A new place drops the " .. #self.s.kinds .. " unsaved steps. Go on?") then
    return
  end
  local name = askName(self.app, "Name this place")
  if not name then
    return
  end
  local data = self:send("rec_mark_place", { name = name })
  if data then
    self.s.place, self.s.kinds, self.s.mark = name, {}, nil
    self.app:libChanged(self.tid)
    self:say("Place " .. name .. " marked")
  end
end

-- Refuses to overwrite an existing name without asking.
function Rec:freeName(kind, name)
  local names = self.app:libNames(self.tid, kind, true)
  for _, n in ipairs(names or {}) do
    if n == name then
      return self.app.ui:confirm(name .. " exists. Replace it?")
    end
  end
  return true
end

function Rec:endPattern()
  local ui = self.app.ui
  if not self.s.place then
    return ui:notice("End pattern", { remote_app.ERRORS.no_place })
  end
  local name = askName(self.app, "Save the pattern as")
  if not name or not self:freeName("patterns", name) or not self:freeName("jobs", name) then
    return
  end
  local data, err, code, refusal = self.app:call(self.tid, "rec_end_pattern", { name = name }, remote_app.SLOW)
  if not data and code == "not_at_place" and refusal.offerReturn == true then
    local moves = route_util.isInt(refusal.moves) and refusal.moves or "?"
    if not ui:confirm("Not at " .. self.s.place .. ". Drive back (" .. moves .. " moves) and save?") then
      return
    end
    data = self:send("rec_end_pattern", { name = name, returnFirst = true })
  elseif not data then
    if code == "not_recording" then
      return self:lost()
    end
    return self:say(err)
  end
  if data then
    self.s.kinds, self.s.mark = {}, nil
    self.app:libChanged(self.tid)
    local lines = { "Saved " .. (str(data.saved) or "pattern") .. " " .. name .. " (" .. tostring(data.steps) .. " steps)." }
    if data.saved == "job" then
      lines[#lines + 1] = "It has logic blocks, so it is a job: run it with goto " .. self.s.place .. " + call."
    end
    ui:notice("Saved", lines)
    self:say("Saved " .. name)
  end
end

-- Observes front/up/down and lets the player pick a "like now" condition, or build one.
function Rec:likeNow(title)
  local ui = self.app.ui
  local i = ui:menu(title or "Look at", { "front", "up", "down", "Build a condition" })
  if not i then
    return nil
  elseif i == 4 then
    return forms.cond(self.app, self.tid)
  end
  local data = self:send("rec_observe", { dir = compose.DIRS[i] })
  if not data then
    return nil
  end
  local list = M.cleanSuggestions(data.suggestions)
  if #list == 0 then
    ui:notice("Look", { "Nothing to suggest there." })
    return nil
  end
  local labels = {}
  for n, s in ipairs(list) do
    labels[n] = s.label
  end
  local pick = ui:menu("Until/while it...", labels)
  return pick and list[pick].cond or nil
end

function Rec:observe()
  local cond = self:likeNow()
  if not cond then
    return
  end
  local i = self.app.ui:menu("Use it as", { "Wait until this", "Repeat stretch until", "Only if (stretch)",
    "Only if not (stretch)" })
  if i == 1 then
    if self:send("rec_wait", { cond = cond }) then
      self:push("block")
      self:say("Added wait until " .. compose.describeCond(cond))
    end
  elseif i == 2 then
    self:repeatStretch(cond)
  elseif i == 3 or i == 4 then
    self:onlyIf(cond, i == 4)
  end
end

function Rec:needMark()
  if not self.s.mark then
    self.app.ui:notice("Stretch", { "Press M where the stretch starts, do one round, then use this." })
    return false
  end
  return true
end

-- The shift between rounds: false (none), an op, or nil (cancelled).
function Rec:askShift()
  local ends, last = self:endsWithMove()
  local items = { ends and ("Last move (" .. tostring(last and last.op or "move") .. ") shifts") or "No shift" }
  for _, op in ipairs(compose.MOVES) do
    items[#items + 1] = "Shift: " .. op
  end
  local i = self.app.ui:menu("Between rounds", items)
  if not i then
    return nil
  end
  return i > 1 and compose.MOVES[i - 1] or false
end

function Rec:repeatStretch(cond)
  if not self:needMark() then
    return
  end
  local ui = self.app.ui
  local body = { untilCond = cond }
  if not cond then
    local i = ui:menu("Stop after", { "A number of rounds", "Until (look at a block)", "Until (build a condition)" })
    if not i then
      return
    elseif i == 2 then
      body.untilCond = self:likeNow("Until it is like now")
    elseif i == 3 then
      body.untilCond = forms.cond(self.app, self.tid, "Until")
    end
    if i > 1 and not body.untilCond then
      return
    end
  end
  local ok, rounds = forms.field(self.app, self.tid, { key = "maxRounds", type = "int", min = 1, max = route_library.MAX_ROUNDS,
    optional = body.untilCond ~= nil, label = body.untilCond and "Most rounds (blank: no limit)" or "Rounds" })
  if not ok then
    return
  end
  body.maxRounds = rounds
  local note = compose.fuelNote({ k = "repeat", untilCond = body.untilCond, maxRounds = body.maxRounds })
  if note then
    ui:notice("Repeat", { note })
  end
  local shift = self:askShift()
  if shift == nil then
    return
  end
  body.shift = shift or nil
  local data = self:send("rec_wrap_repeat", body)
  if data then
    if body.shift then
      self:push("move", { op = body.shift })
    end
    self:wrapStretch()
    self:say("Repeat" .. (body.shift and (" with shift " .. body.shift) or "") .. " wraps " .. tostring(data.steps) .. " steps")
  end
end

function Rec:onlyIf(cond, negate)
  if not self:needMark() then
    return
  end
  if not cond then
    cond = self:likeNow("Only if it is")
    if not cond then
      return
    end
    local i = self.app.ui:menu("Run the stretch", { "Only if this", "Only if not this" })
    if not i then
      return
    end
    negate = i == 2
  end
  local data = self:send("rec_wrap_if", { cond = cond, negate = negate or nil })
  if data then
    self:wrapStretch()
    self:say((negate and "Only if not " or "Only if ") .. compose.describeCond(cond))
  end
end

function Rec:blueprint()
  if not self.s.bp then
    if self:send("rec_bp_start") then
      self.s.bp = true
      self:say("Blueprint started: place blocks")
    end
    return
  end
  local name = askName(self.app, "Save the blueprint as")
  if not name or not self:freeName("blueprints", name) then
    return
  end
  local data = self:send("rec_bp_end", { name = name })
  if data then
    self.s.bp = false
    self.app:libChanged(self.tid)
    local lines = { "Blueprint " .. name .. ": " .. tostring(data.cells) .. " blocks." }
    local items = {}
    for item, n in pairs(type(data.materials) == "table" and data.materials or {}) do
      if route_util.validItem(item) and route_util.isInt(n) then
        items[#items + 1] = n .. " " .. compose.short(item)
      end
    end
    table.sort(items)
    for _, line in ipairs(items) do
      lines[#lines + 1] = line
    end
    self.app.ui:notice("Blueprint", lines)
    self:say("Saved blueprint " .. name)
  end
end

-- Returns true when recording stopped.
function Rec:stop()
  local n = #self.s.kinds
  if n > 0 and not self.app.ui:confirm("Stop? The " .. n .. " unsaved steps are dropped.") then
    return false
  end
  local data = self:send("rec_stop")
  return data ~= nil
end

local UI = {
  place = Rec.markPlace, ["end"] = Rec.endPattern, more = Rec.more, observe = Rec.observe,
  ["repeat"] = function(self)
    self:repeatStretch(nil)
  end,
  ["if"] = function(self)
    self:onlyIf(nil, false)
  end,
  blueprint = Rec.blueprint,
}

-- The Record screen for turtle tid. Returns when the player stops or leaves.
function M.screen(app, tid)
  local self = setmetatable({ app = app, tid = tid, s = blankState(), last = "" }, Rec)
  if not self:start() then
    return
  end
  while not self.quit do
    self:draw()
    local ev, p1, p2 = app.ui.pull()
    local cmd = M.command(ev, p1, p2)
    if ev == "key" and p1 == keys.tab then
      return
    elseif cmd and cmd.send == "rec_move" then
      local data = self:send("rec_move", { op = cmd.op })
      if data then
        self:push("move", { op = cmd.op })
        self:inspect(data.inspect)
        self:say("Moved " .. cmd.op)
      end
    elseif cmd and cmd.send == "rec_undo" then
      self:undo()
    elseif cmd and cmd.send == "rec_mark_start" then
      local data = self:send("rec_mark_start")
      if data then
        self.s.mark = route_util.isInt(data.mark) and data.mark or #self.s.kinds + 1
        self:say("Stretch starts here")
      end
    elseif cmd and cmd.ui == "action" then
      self:action(cmd.action)
    elseif cmd and cmd.ui == "stop" then
      if self:stop() then
        return
      end
    elseif cmd and UI[cmd.ui] then
      UI[cmd.ui](self)
    end
  end
end

return M
