-- Route turtle job results (state/route/results.dat): the last done/failed results, kept
-- so a starter that was out of range gets its result with status, and each sender's last
-- run message id with its jobId, so a run retried across a reboot is acked again instead
-- of running twice (route_proto's dedup lives in RAM only).
-- File: { v = 1, results = { oldest .. newest }, runs = { [sender] = { id, jobId, done } } }.
local route_util = require("src.lib.route_util")
local state = require("turtle_lib.state")

local M = {}
M.VERSION = 1
M.PATH = "state/route/results.dat"
M.MAX = 20

local copy = route_util.copy
local isInt = route_util.isInt

-- Message-safe fields (used by route_service for results, progress and refusals).
M.MAX_TEXT = 200
M.MAX_PATH = 8

function M.text(v)
  return tostring(v):sub(1, M.MAX_TEXT)
end

-- A step path as a flat list of at most MAX_PATH indices, or nil.
function M.flatPath(path)
  if type(path) ~= "table" then
    return nil
  end
  local out = {}
  for i = 1, math.min(#path, M.MAX_PATH) do
    out[i] = isInt(path[i]) and path[i] or nil
  end
  return out
end

-- A failure reduced to message-safe fields: scalars (strings cut) and a flat step path.
function M.summarize(f)
  local out = {}
  for k, v in pairs(type(f) == "table" and f or {}) do
    local vt = type(v)
    if type(k) == "string" and (vt == "number" or vt == "boolean") then
      out[k] = v
    elseif type(k) == "string" and vt == "string" then
      out[k] = M.text(v)
    end
  end
  out.path = type(f) == "table" and M.flatPath(f.path) or nil
  if type(f) == "table" and type(f.block) == "table" and type(f.block.name) == "string" then
    out.block = M.text(f.block.name)
  end
  return out
end

function M.poseCopy(p)
  if type(p) ~= "table" then
    return nil
  end
  return { x = p.x, y = p.y, z = p.z, f = p.f }
end

function M.migrate(data)
  if type(data) ~= "table" then
    return nil, "results data is not a table"
  end
  if data.v ~= M.VERSION then
    return nil, "unsupported results version " .. tostring(data.v)
  end
  local out = { v = M.VERSION, results = {}, runs = {} }
  for _, r in ipairs(type(data.results) == "table" and data.results or {}) do
    if type(r) == "table" and (r.type == "done" or r.type == "failed") and type(r.jobId) == "string" then
      out.results[#out.results + 1] = r
    end
  end
  while #out.results > M.MAX do
    table.remove(out.results, 1)
  end
  for from, run in pairs(type(data.runs) == "table" and data.runs or {}) do
    if isInt(from) and type(run) == "table" and type(run.id) == "string" and type(run.jobId) == "string" then
      out.runs[from] = { id = run.id, jobId = run.jobId, done = run.done == true or nil }
    end
  end
  return out
end

local Results = {}
Results.__index = Results

-- A missing or unreadable file starts empty.
function M.open(path)
  path = path or M.PATH
  local data = M.migrate(state.load(path, { v = M.VERSION })) or { v = M.VERSION, results = {}, runs = {} }
  return setmetatable({ path = path, data = data }, Results)
end

function Results:save()
  return state.save(self.path, self.data, { stream = true })
end

-- The jobId of sender's last run when id is that run's message id (a retry), else nil.
function Results:retryOf(sender, id)
  local run = self.data.runs[sender]
  return run and run.id == id and run.jobId or nil
end

-- Remembers sender's run (message id and jobId) before the work starts.
function Results:started(sender, id, jobId)
  if isInt(sender) then
    self.data.runs[sender] = { id = id, jobId = jobId }
    return self:save()
  end
  return true
end

-- Keeps a result { type, jobId, to = sender?, ... } (newest last) and marks its run done.
function Results:add(res, noSave)
  local list = self.data.results
  list[#list + 1] = res
  while #list > M.MAX do
    table.remove(list, 1)
  end
  local run = isInt(res.to) and self.data.runs[res.to]
  if run and run.jobId == res.jobId then
    run.done = true
  end
  if not noSave then
    return self:save()
  end
  return true
end

-- Runs acked before a reboot that never finished and left no job state (savedId is the
-- saved job's id, if any): each gets a failed "interrupted" result.
function Results:reconcile(savedId, t)
  local changed = false
  for from, run in pairs(self.data.runs) do
    if not run.done and run.jobId ~= savedId then
      self:add({ type = "failed", reason = "interrupted", jobId = run.jobId, to = from, t = t }, true)
      changed = true
    end
  end
  if changed then
    return self:save()
  end
  return true
end

-- sender's newest result (a copy without the address), or nil.
function Results:lastFor(sender)
  local list = self.data.results
  for i = #list, 1, -1 do
    if list[i].to == sender then
      local r = copy(list[i])
      r.to = nil
      return r
    end
  end
  return nil
end

function Results:newest()
  local list = self.data.results
  return list[#list]
end

return M
