-- Route turtle transfer log ("document what was moved"): every take and drop that moved
-- items, every note step and every cell a shape skipped (kind "skipped": item = the block,
-- if known; from = "x,y,z"; to = the reason), as a bounded list (oldest dropped), plus
-- per-item totals per job run that outlive the dropped entries. add() only changes memory; the caller saves
-- once per finished step (route_job does). File: { v = 1, entries = { oldest .. newest },
-- runs, order }.
local route_util = require("src.lib.route_util")
local state = require("turtle_lib.state")

local M = {}
M.VERSION = 1
M.PATH = "state/route/transfers.dat"
M.DEFAULT_MAX = 500
-- Runs whose totals are kept; the oldest run's totals go first.
M.MAX_RUNS = 20
M.MAX_TEXT = 200
-- Longer job, run, from and to labels are cut to this length, never refused.
M.MAX_LABEL = 64

local KINDS = { take = true, drop = true, note = true, skipped = true }
local copy = route_util.copy
local isInt = route_util.isInt

-- A label cut to MAX_LABEL, nil when absent; false when it is not a string.
local function label(v)
  if v == nil then
    return nil
  end
  if type(v) ~= "string" then
    return false
  end
  return v:sub(1, M.MAX_LABEL)
end

-- A clean copy of a valid entry, or nil.
local function cleanEntry(e)
  if type(e) ~= "table" or not KINDS[e.kind] or type(e.t) ~= "number" then
    return nil
  end
  local job, run, from, to = label(e.job), label(e.run), label(e.from), label(e.to)
  if job == false or run == false or from == false or to == false then
    return nil
  end
  if e.kind == "skipped" then
    if not ((e.item == nil or route_util.validItem(e.item)) and type(from) == "string") then
      return nil
    end
  elseif e.kind == "note" then
    if type(e.text) ~= "string" or #e.text == 0 or #e.text > M.MAX_TEXT then
      return nil
    end
  elseif not (route_util.validItem(e.item) and isInt(e.count) and e.count > 0) then
    return nil
  end
  return { t = e.t, job = job, run = run, kind = e.kind, item = e.item, count = e.count, from = from, to = to,
    text = e.text }
end

-- Valid file data with bad entries and totals dropped, or nil, err.
function M.migrate(data)
  if type(data) ~= "table" then
    return nil, "transfer log is not a table"
  end
  if data.v ~= M.VERSION then
    return nil, "unsupported transfer log version " .. tostring(data.v)
  end
  local out = { v = M.VERSION, entries = {}, runs = {}, order = {} }
  for _, e in ipairs(type(data.entries) == "table" and data.entries or {}) do
    out.entries[#out.entries + 1] = cleanEntry(e)
  end
  for _, run in ipairs(type(data.order) == "table" and data.order or {}) do
    local items = type(data.runs) == "table" and data.runs[run]
    if type(run) == "string" and type(items) == "table" and not out.runs[run] then
      local clean = {}
      for item, n in pairs(items) do
        if type(item) == "string" and type(n) == "table" and isInt(n.taken) and isInt(n.dropped) then
          clean[item] = { taken = n.taken, dropped = n.dropped }
        end
      end
      out.runs[run] = clean
      out.order[#out.order + 1] = run
    end
  end
  return out
end

local Log = {}
Log.__index = Log

-- opts: { max = entries kept }. A missing or unreadable file starts an empty log.
function M.open(path, opts)
  opts = opts or {}
  local self = setmetatable({}, Log)
  self.path = path or M.PATH
  self.max = isInt(opts.max) and opts.max > 0 and opts.max or M.DEFAULT_MAX
  self.data = M.migrate(state.load(self.path, { v = M.VERSION }))
    or { v = M.VERSION, entries = {}, runs = {}, order = {} }
  while #self.data.entries > self.max do
    table.remove(self.data.entries, 1)
  end
  return self
end

function Log:save()
  return state.save(self.path, self.data, { stream = true })
end

local function addTotals(data, e)
  if (e.kind ~= "take" and e.kind ~= "drop") or e.run == nil then
    return
  end
  local items = data.runs[e.run]
  if not items then
    items = {}
    data.runs[e.run] = items
    data.order[#data.order + 1] = e.run
    while #data.order > M.MAX_RUNS do
      data.runs[table.remove(data.order, 1)] = nil
    end
  end
  local n = items[e.item] or { taken = 0, dropped = 0 }
  items[e.item] = n
  if e.kind == "take" then
    n.taken = n.taken + e.count
  else
    n.dropped = n.dropped + e.count
  end
end

-- Adds an entry { t, job, run, kind = "take"|"drop"|"note"|"skipped", item, count, from, to, text }
-- in memory (call save() to keep it). Returns true, or nil, err.
function Log:add(entry)
  local e = cleanEntry(entry)
  if not e then
    return nil, "bad log entry"
  end
  local entries = self.data.entries
  entries[#entries + 1] = e
  while #entries > self.max do
    table.remove(entries, 1)
  end
  addTotals(self.data, e)
  return true
end

-- Up to n entries, newest first (copies).
function Log:entries(n)
  local out, entries = {}, self.data.entries
  for i = #entries, math.max(1, #entries - (n or #entries) + 1), -1 do
    out[#out + 1] = copy(entries[i])
  end
  return out
end

-- { [item] = { taken, dropped } } for a run (empty when unknown).
function Log:totals(runId)
  return copy(self.data.runs[runId] or {})
end

return M
