-- Pocket remote core: the paired turtle list, requests with readable errors, the event
-- pump the screens read from, and cleaning of turtle replies before anything is drawn.
--
-- One coroutine: screens wait in app:pull() (through ui_lib.widgets), which hands out key and
-- timer events and handles route.v1 messages itself: messages queued by the endpoint
-- during a request first (ep:receive drains that queue), then rednet_message events.
-- An `ask` from a turtle opens the Answer screen at once (app.onAsk), whatever screen is
-- open; the screen underneath redraws afterwards. Nothing here starts timers or polls.
--
-- Every reply field is untrusted: clean* functions keep only fields of the right type,
-- with strings cut and control characters replaced.
local widgets = require("ui_lib.widgets")
local route_proto = require("src.lib.route_proto")
local route_util = require("src.lib.route_util")
local state = require("turtle_lib.state")

local M = {}
M.STATE_FILE = "state/route/remote.dat"
M.MAX_TEXT = 64
M.MAX_DETAIL = 120
M.MAX_CHOICES = 8
-- Request timing: status polls must stay short; recorded moves and actions are acked
-- after the turtle ran them.
M.FAST = { timeout = 1, retries = 1 }
M.CALL = { timeout = 2, retries = 3 }
M.SLOW = { timeout = 4, retries = 4 }

local isInt = route_util.isInt
local POSE_STATES = { known = true, pending = true, unknown = true }
local COMPASS = { north = true, east = true, south = true, west = true }

-- Cleaning --------------------------------------------------------------------------------

function M.str(v, max)
  if type(v) ~= "string" then
    return nil
  end
  return (v:gsub("%c", "?")):sub(1, max or M.MAX_TEXT)
end
local str = M.str

local function int(v)
  return isInt(v) and v or nil
end

function M.pose(p)
  if type(p) ~= "table" or not (isInt(p.x) and isInt(p.y) and isInt(p.z) and isInt(p.f)) or p.f < 0 or p.f > 3 then
    return nil
  end
  return { x = p.x, y = p.y, z = p.z, f = p.f }
end

function M.cleanResult(r)
  if type(r) ~= "table" or (r.type ~= "done" and r.type ~= "failed") then
    return nil
  end
  return { type = r.type, job = str(r.job), jobId = str(r.jobId), reason = str(r.reason), detail = str(r.detail, M.MAX_DETAIL),
    step = int(r.step), resumable = r.resumable == true }
end

-- A facing question { qid, kind = "facing", choices }, or nil.
function M.cleanAsk(a)
  if type(a) ~= "table" or a.kind ~= "facing" or type(a.choices) ~= "table" then
    return nil
  end
  local choices = {}
  for _, c in ipairs(a.choices) do
    if type(c) == "string" and #choices < M.MAX_CHOICES then
      choices[#choices + 1] = str(c, 16)
    end
  end
  if #choices == 0 then
    return nil
  end
  return { qid = str(a.qid), kind = "facing", choices = choices }
end

local function cleanJob(j)
  if type(j) ~= "table" then
    return nil
  end
  return { name = str(j.name), id = str(j.id), kind = str(j.kind), step = int(j.step), text = str(j.text) }
end

-- The status ack, cleaned. The pose is kept only when the turtle confirmed it.
function M.cleanStatus(d)
  d = type(d) == "table" and d or {}
  local ps = POSE_STATES[d.poseState] and d.poseState or "unknown"
  local pose = ps == "known" and M.pose(d.pose) or nil
  local fuel = int(d.fuel) or str(d.fuel, 12)
  return {
    label = str(d.label), paired = d.paired == true, busy = d.busy == true, poseState = ps, pose = pose,
    compass = pose and COMPASS[d.compass] and d.compass or nil, dock = d.dock == true, fuel = fuel,
    mapCells = int(d.mapCells), mapFull = d.mapFull == true, recording = d.recording == true,
    job = cleanJob(d.job), saved = type(d.saved) == "table" and { name = str(d.saved.name), step = int(d.saved.step) } or nil,
    last = M.cleanResult(d.last), ask = M.cleanAsk(d.ask),
  }
end

function M.poseText(p, compass)
  return string.format("%d,%d,%d %s", p.x, p.y, p.z, compass and compass:sub(1, 1):upper() or ("f" .. p.f))
end

function M.resultText(r)
  if not r then
    return "none"
  end
  local text = r.type .. " " .. (r.job or r.jobId or "?")
  if r.reason then
    text = text .. ": " .. r.reason
  end
  if r.detail then
    text = text .. " (" .. r.detail .. ")"
  end
  return text
end

-- Title bar state of the Status screen: a failed last poll is error (an unreachable turtle
-- never looks fine, whatever status was seen before), no status yet is wait.
function M.statusState(st, err)
  if err then
    return "error"
  end
  if not st then
    return "wait"
  end
  return (st.job and "busy") or (st.ask and "wait") or "ok"
end

-- Status screen lines for a cleaned status.
function M.statusLines(st)
  local lines = {}
  if st.job then
    lines[#lines + 1] = "Job: " .. (st.job.name or "?")
    lines[#lines + 1] = "Step " .. (st.job.step or "?") .. " " .. (st.job.text or "")
  elseif st.recording then
    lines[#lines + 1] = "Job: recording"
  else
    lines[#lines + 1] = "Job: idle"
  end
  if st.pose then
    lines[#lines + 1] = "Pose " .. M.poseText(st.pose, st.compass)
  elseif st.poseState == "pending" then
    lines[#lines + 1] = "Pose: checking (unconfirmed)"
  elseif st.dock then
    lines[#lines + 1] = "Pose: lost - use Recover"
  else
    lines[#lines + 1] = "Pose: no dock set up"
  end
  lines[#lines + 1] = "Fuel " .. tostring(st.fuel or "?") .. "  Map " .. tostring(st.mapCells or "?")
  if st.mapFull then
    lines[#lines + 1] = "! Map full: new cells are not kept"
  end
  if st.saved then
    lines[#lines + 1] = "Stopped: " .. (st.saved.name or "?") .. (st.saved.step and (" step " .. st.saved.step) or "")
  end
  if st.ask then
    lines[#lines + 1] = "! Asks which way it faces"
  end
  lines[#lines + 1] = "Last: " .. M.resultText(st.last)
  return lines
end

-- Errors ----------------------------------------------------------------------------------

M.ERRORS = {
  timeout = "No answer: out of range or off?",
  ["no modem"] = "No modem.",
  not_paired = "Not paired with this turtle.",
  busy = "Busy with a job.",
  recording = "Recording: stop it first.",
  not_recording = "Recording ended (turtle restarted).",
  unknown_pose = "Pose not confirmed: use Recover.",
  no_dock = "No dock set up on the turtle.",
  job_in_progress = "A stopped job waits: resume or abort it.",
  in_use = "Still used by",
  pose_not_unknown = "Pose is not lost: no re-zero needed.",
  pose_known = "Pose is known: no recovery drive.",
  answer_first = "Answer the turtle's question first.",
  not_busy = "Nothing to abort.",
  no_saved_job = "No stopped job to resume.",
  bad_name = "Names: letters, digits, _ or -, up to 32.",
  rejected = "Turtle rejected it",
  too_large = "Too large for one message.",
  ["wrong code"] = "Wrong code.",
  ["not pairing"] = "No code shown: press P on the turtle.",
  unknown_name = "Not in the library (anymore).",
  no_question = "The question was already answered.",
  stale_question = "That question is over.",
  bad_action = "The turtle cannot record this action.",
  not_at_place = "Not back at the place.",
  no_place = "Mark a place first (P).",
  no_mark = "Mark the stretch start first (M).",
  empty_stretch = "Nothing recorded since the mark.",
  nothing_to_undo = "Nothing to undo.",
  blocked = "Blocked.",
}

-- Readable text for a refusal (data: the refusal's ack data, untrusted).
function M.errText(err, data)
  local text = M.ERRORS[err] or str(tostring(err), M.MAX_TEXT)
  local detail = type(data) == "table" and str(data.detail, M.MAX_DETAIL)
  if detail then
    text = text .. ": " .. detail
  end
  return text
end

-- App ---------------------------------------------------------------------------------------

local function migrate(data)
  data = type(data) == "table" and data or {}
  local labels = {}
  for id, label in pairs(type(data.labels) == "table" and data.labels or {}) do
    if isInt(id) and type(label) == "string" then
      labels[id] = str(label)
    end
  end
  return { v = 1, labels = labels }
end
M.migrate = migrate

local App = {}
App.__index = App

-- opts: term, client (route_client), pullEvent?, statePath?, onAsk(app, from, ask)?
function M.new(opts)
  local app = setmetatable({
    client = opts.client,
    ep = opts.client.ep,
    rawPull = opts.pullEvent or function(...)
      return os.pullEvent(...)
    end,
    statePath = opts.statePath or M.STATE_FILE,
    onAsk = opts.onAsk,
    asks = {},
    last = {},
    notice = nil,
    answering = false,
    names = {},
  }, App)
  app.data = migrate(state.load(app.statePath, { v = 1, labels = {} }))
  app.ui = widgets.new(opts.term, { pullEvent = function()
    return app:pull()
  end })
  return app
end

function App:save()
  return state.save(self.statePath, self.data)
end

function App:label(id)
  return self.data.labels[id] or ("#" .. tostring(id))
end

function App:setLabel(id, label)
  label = str(label)
  if label and self.data.labels[id] ~= label then
    self.data.labels[id] = label
    self:save()
  end
end

-- Paired turtles: { { id, label } }, sorted by label.
function App:turtles()
  local out = {}
  for _, id in ipairs(self.ep:pairedIds()) do
    out[#out + 1] = { id = id, label = self:label(id) }
  end
  table.sort(out, function(a, b)
    return a.label < b.label
  end)
  return out
end

function App:forget(id)
  self.ep:unpair(id)
  self.data.labels[id] = nil
  self.names[id] = nil
  self:save()
end

-- Sends one request. Returns ack data, or nil, readable text, err code, refusal data
-- (untrusted, as sent).
function App:call(id, msgType, body, opts)
  local data, err, refusal = self.client:callId(id, msgType, body or {}, opts or M.CALL)
  if not data then
    return nil, M.errText(err, refusal), err, type(refusal) == "table" and refusal or {}
  end
  return data
end

-- Library names of a kind (cached until the library changes): names, info | nil, text.
function App:libNames(id, kind, fresh)
  local cache = self.names[id] or {}
  self.names[id] = cache
  if cache[kind] and not fresh then
    return cache[kind].names, cache[kind].info
  end
  local data, err = self:call(id, "lib_get", { kind = kind })
  if not data then
    return nil, err
  end
  local names, info = {}, {}
  for _, n in ipairs(type(data.names) == "table" and data.names or {}) do
    if route_util.validName(n) then
      names[#names + 1] = n
      info[n] = type(data.info) == "table" and type(data.info[n]) == "table" and data.info[n] or {}
    end
  end
  cache[kind] = { names = names, info = info }
  return names, info
end

function App:libChanged(id)
  self.names[id] = nil
end

-- One full library entry: entry | nil, text.
function App:entry(id, kind, name)
  local data, err = self:call(id, "lib_get", { kind = kind, name = name })
  if not data then
    return nil, err
  end
  if type(data.entry) ~= "table" then
    return nil, "Bad entry in the reply."
  end
  return data.entry
end

-- Network messages ---------------------------------------------------------------------------

function App:onNet(from, raw)
  local msg = self.ep:accept(from, raw)
  if type(msg) ~= "table" then
    return
  end
  local who = self:label(from)
  if msg.type == "ask" then
    local q = M.cleanAsk(msg)
    if q then
      self.asks[from] = q
    else
      self.notice = who .. ": " .. (str(msg.kind) or "notice")
    end
  elseif msg.type == "done" or msg.type == "failed" then
    local r = M.cleanResult(msg)
    self.last[from] = r
    self.notice = who .. ": " .. M.resultText(r)
  elseif msg.type == "progress" then
    self.progress = self.progress or {}
    self.progress[from] = { job = str(msg.job), step = int(msg.step), text = str(msg.text), pose = M.pose(msg.pose) }
  end
end

-- Opens the Answer screen for open questions, one at a time (never nested).
function App:handleAsks()
  if self.answering or not self.onAsk then
    return
  end
  self.answering = true
  while next(self.asks) ~= nil do
    local from, q = next(self.asks)
    self.asks[from] = nil
    local ok, err = pcall(self.onAsk, self, from, q)
    if not ok then
      self.answering = false
      error(err, 0)
    end
  end
  self.answering = false
end

-- The next event for a screen. Network messages are handled here; a screen then gets
-- widgets.REDRAW so it redraws with what changed.
function App:pull()
  if self.ep:hasPending() then
    self:onNet(self.ep:receive())
    self:handleAsks()
    return widgets.REDRAW
  end
  local ev = table.pack(self.rawPull())
  if ev[1] == "rednet_message" then
    if ev[4] == route_proto.PROTOCOL then
      self:onNet(ev[2], ev[3])
      self:handleAsks()
    end
    return widgets.REDRAW
  end
  return table.unpack(ev, 1, ev.n)
end

return M
