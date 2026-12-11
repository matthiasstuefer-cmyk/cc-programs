-- route_screen: the route turtle's status board. model(view, opts) maps a Service:view() to a ui_lib.board
-- patch; bind(board, svc, opts) pushes that patch on the turtle's own state changes (the caller refreshes
-- on route_service.REDRAW_EVENT and the pairing-code timer, nothing else); bindKeys() wires the keys. This
-- is the only place route state becomes a board model. No timers, no polling: an idle turtle does no work.
--
-- Header state: wait (a question is open, or the pose is not known, or the idle turtle is low on fuel,
-- or a stopped job waits for a resume) / busy (a job runs or a recording is open) / error (a job stopped
-- with a reason) / ok (idle and docked).
-- Rows: Pairing (the code, focus) or Paired, Pose, Job, Last, Fuel (gauge below fuelMargin = bad, or
-- "unlimited"), Map (cell count; the row turns bad with " FULL" when the map is full).
-- code(view, opts) -> code, text names the same branch in the shared status vocabulary (net_lib): both
-- functions read the view through one local helper. route_code_branches tests agreement across branches.
-- bind() sends the code and text to opts.presence.
-- opts: fuelMargin; buttons (a list for the board, from route_turtle.lua: pair Allow/Deny, Unpair all); pair + pairText (a
-- waiting net_lib pair request and ui_lib.pair_prompt.heading of it: one notice); presence (a net_lib.presence, optional; nil announces nothing); and notes (a list of
-- lines the program wants shown, e.g. the installer's update lines): each is a "Note" notice after the
-- state's own, without changing the state. dynamic (a function returning more opts, read at every refresh).
local text = require("ui_lib.text")
local route_service = require("src.lib.route_service")

local M = {}

M.QUESTION = {
  heading = "Which way does it face?",
  text = "Arrow keys (up = north) or N E S W here, or answer on the pocket.",
  role = "active",
}
M.HINT_FACE = "Arrows/NESW face"
M.PAIR_HEADING = "Pair request"

local RESUME = "press R on the pocket Status to resume, or A to abort."
M.TODO = {
  inventory_full = "Empty the turtle, then " .. RESUME,
  target_full = "Empty the target, then " .. RESUME,
  out_of_items = "Put the missing items in the turtle, then " .. RESUME,
  missing_item = "Put the missing items in the turtle, then " .. RESUME,
  not_enough_items = "Put the missing items in the turtle, then " .. RESUME,
  shape_low_fuel = "Refuel the turtle, then " .. RESUME,
  no_fuel = "Refuel the turtle, then " .. RESUME,
  resume_blocked = "Clear the way, then " .. RESUME,
}
M.TODO_DEFAULT = "Fix the cause, then " .. RESUME
M.TODO_POSE = "Drive the turtle onto its dock and use Recover on the pocket."
M.TODO_FUEL = "Put fuel in the turtle."

-- A stop reason as words ("inventory_full" -> "inventory full"): the Last row and the notice heading.
function M.reasonText(reason)
  return (tostring(reason):gsub("_", " "))
end

-- Events that change what the board shows: the service's redraw event, and the turtle's inventory
-- (fuel put in or burnt). Event-driven, so an idle turtle still does no work.
function M.refreshOn(ev)
  return ev == route_service.REDRAW_EVENT or ev == "turtle_inventory"
end

local function poseRow(v)
  if v.poseState == "known" and v.pose then
    return { "Pose", string.format("%d,%d,%d %s", v.pose.x, v.pose.y, v.pose.z, v.compass or ("f" .. v.pose.f)) }
  elseif v.poseState == "pending" then
    if v.recoverRetry then
      return { "Pose", "retrying save " .. v.recoverRetry, "active" }
    elseif v.recoverSaveFailed then
      return { "Pose", "save failed, reboot", "active" }
    end
    return { "Pose", "checking...", "active" }
  elseif not v.dock then
    return { "Pose", "no dock set up", "active" }
  end
  return { "Pose", "unknown", "active" }
end

local function jobRow(v)
  if v.job then
    local step = v.job.step and (" #" .. text.number(v.job.step)) or ""
    local what = v.job.text and v.job.text ~= "" and (" " .. v.job.text) or ""
    return { "Job", tostring(v.job.name) .. step .. what, "active" }
  elseif v.saved then
    return { "Job", tostring(v.saved.name) .. (v.pendingResume and " stopped, waits for pose" or " stopped"), "active" }
  elseif v.recording then
    return { "Job", "recording", "active" }
  end
  return { "Job", "idle" }
end

local function lastRow(v)
  local r = v.last
  if not r then
    return { "Last", "none" }
  end
  local s = tostring(r.type) .. " " .. tostring(r.job or r.jobId)
  if r.reason then
    s = s .. ": " .. M.reasonText(r.reason)
  end
  return { "Last", s, r.type == "failed" and "bad" or (r.type == "done" and "good" or "text") }
end

local function fuelRow(v, opts)
  if type(v.fuel) == "number" and type(v.fuelLimit) == "number" then
    return { "Fuel", gauge = { level = v.fuel, max = v.fuelLimit, low = opts.fuelMargin } }
  elseif type(v.fuel) == "number" then
    return { "Fuel", v.fuel }
  end
  return { "Fuel", "unlimited" }
end

local function mapRow(v)
  local s = text.number(v.mapCells or 0) .. " cells"
  if v.mapFull then
    return { "Map", s .. " FULL", "bad" }
  end
  return { "Map", s }
end

-- True for a job the player (or a net_lib command) paused on purpose: it waits for Resume or Abort.
local function userPaused(v, s)
  return v.saved ~= nil and v.saved.paused == true and not s.active
end

-- The facts both M.model and M.code decide from, so the branch conditions exist once.
local function situation(v, opts)
  local active = v.job ~= nil or v.recording == true
  local last = v.last
  return {
    active = active,
    poseKnown = v.poseState == "known",
    lowFuel = not active and type(v.fuel) == "number" and opts.fuelMargin ~= nil and v.fuel < opts.fuelMargin,
    reason = v.saved and not active and last and last.type == "failed" and last.job == v.saved.name and last.reason or nil,
  }
end

-- The branch of M.model in the shared status vocabulary: code, text. Same order as the model's state:
-- question, active, pose, failed, paused; low fuel only decides an otherwise idle turtle.
function M.code(v, opts)
  opts = opts or {}
  local s = situation(v, opts)
  if v.question then
    return "waiting_answer", "Waiting for the facing"
  elseif s.active then
    if v.job then
      local step = v.job.step and (" #" .. text.number(v.job.step)) or ""
      return "running_job", tostring(v.job.name) .. step
    end
    return "running_job", "Recording"
  elseif not s.poseKnown or v.pendingResume then
    return "waiting_pose", "Waiting for the pose"
  elseif userPaused(v, s) then
    return "stopped", "Paused: " .. tostring(v.saved.name)
  elseif s.reason then
    return "job_failed", M.reasonText(s.reason)
  elseif v.saved then
    return "paused", "Job " .. tostring(v.saved.name) .. " paused"
  elseif s.lowFuel then
    return "need_fuel", "Low on fuel"
  end
  return "idle", "Idle"
end

-- The patch for one view. Every field is given (false clears), so a stale notice or hint never stays.
function M.model(v, opts)
  opts = opts or {}
  local rows = {}
  if v.code then
    rows[1] = { "Pairing", v.code, "focus" }
  else
    rows[1] = { "Paired", (v.paired or 0) > 0 and v.paired or "none" }
  end
  rows[#rows + 1] = poseRow(v)
  rows[#rows + 1] = jobRow(v)
  rows[#rows + 1] = lastRow(v)
  rows[#rows + 1] = fuelRow(v, opts)
  rows[#rows + 1] = mapRow(v)

  local s = situation(v, opts)
  local active, poseKnown, lowFuel, reason = s.active, s.poseKnown, s.lowFuel, s.reason
  local state = "ok"
  local notices = {}
  if v.question then
    state = "wait"
    notices[#notices + 1] = { heading = M.QUESTION.heading, text = M.QUESTION.text, role = M.QUESTION.role }
  elseif active then
    state = "busy"
  elseif not poseKnown or v.pendingResume then
    state = "wait"
    if v.poseState ~= "pending" then
      notices[#notices + 1] = { heading = "Waiting for the pose", text = M.TODO_POSE, role = "active" }
    end
  elseif userPaused(v, s) then
    state = "off" -- stopped on purpose: the net_lib code is stopped (state off)
    notices[#notices + 1] = { heading = "Paused: " .. tostring(v.saved.name),
      text = "Resume or Abort it from the pocket Status or a paired computer.", role = "active" }
  elseif reason then
    state = "error"
    local where = v.saved.step and (" at step " .. text.number(v.saved.step)) or ""
    notices[#notices + 1] = { heading = "Stopped: " .. M.reasonText(reason),
      text = tostring(v.saved.name) .. " stopped" .. where .. ". " .. (M.TODO[reason] or M.TODO_DEFAULT), role = "bad" }
  elseif v.saved then
    state = "wait"
    notices[#notices + 1] = { heading = "Job " .. tostring(v.saved.name) .. " paused",
      text = "Press R on the pocket Status to resume, or A to abort.", role = "active" }
  end
  if lowFuel and state ~= "error" then
    state = state == "ok" and "wait" or state
    notices[#notices + 1] = { heading = "Low on fuel", text = M.TODO_FUEL, role = "bad" }
  end
  -- Notes from the program (opts.notes: the installer's update lines), one notice each, after the state's.
  -- A waiting pair request (opts.pair, from net_lib.command:pending()): a short heading, the wrapped text. It is
  -- added last, so it is the newest notice; the board keeps the newest and the action row (Allow / Deny) outranks
  -- notices, so older notices fold behind the more-marker instead.
  for _, note in ipairs(opts.notes or {}) do
    notices[#notices + 1] = { heading = "Note", text = note, role = "active" }
  end
  if opts.pair then
    notices[#notices + 1] = { heading = M.PAIR_HEADING, text = opts.pairText, role = "focus" }
  end
  return {
    state = state,
    rows = rows,
    notices = #notices > 0 and notices or false,
    hints = v.question and M.HINT_FACE or false,
    buttons = opts.buttons or false,
  }
end

-- The numbers the network sees: fuel (when the turtle has a finite tank) and the map's cell count.
function M.values(v)
  local out = {}
  if type(v.fuel) == "number" then
    out[#out + 1] = { label = "Fuel", value = v.fuel }
  end
  if type(v.mapCells) == "number" then
    out[#out + 1] = { label = "Map", value = v.mapCells }
  end
  return out
end

-- opts with opts.dynamic() merged in (what changes between refreshes: the pair request and the buttons).
local function optsNow(opts)
  if not (opts and type(opts.dynamic) == "function") then
    return opts
  end
  local out = {}
  for k, v in pairs(opts) do
    out[k] = v
  end
  for k, v in pairs(opts.dynamic() or {}) do
    out[k] = v
  end
  return out
end

-- Sets the board from the service's view now and returns refresh(), the function to call on every state
-- change (it only calls board:set, which queues one redraw when the model really changed).
function M.bind(b, svc, opts)
  local presence = opts and opts.presence
  local function refresh()
    local v = svc:view()
    local now = optsNow(opts)
    b:set(M.model(v, now))
    if presence then
      local code, label = M.code(v, now)
      presence:set({ code = code, text = label, values = M.values(v) })
    end
  end
  refresh()
  return refresh
end

local ARROW_COMPASS = { [keys.up] = "north", [keys.right] = "east", [keys.down] = "south", [keys.left] = "west" }
local CHAR_COMPASS = { n = "north", e = "east", s = "south", w = "west" }

-- The board shows no list, table or pages (rows and notices only, which fit the 26x10 minimum because notices
-- take rows from the body), so there is no page or scroll for these keys to replace.
-- P calls pair(); the arrow keys (up = north) and N E S W answer the facing question, only while svc.question.
function M.bindKeys(b, svc, pair)
  local function answerer(compass)
    return function()
      if svc.question then
        svc:answer(compass)
      end
    end
  end
  b:onKey("p", pair, "P pair")
  for key, compass in pairs(ARROW_COMPASS) do
    b:onKey(key, answerer(compass))
  end
  for char, compass in pairs(CHAR_COMPASS) do
    b:onKey(char, answerer(compass))
  end
end

return M
