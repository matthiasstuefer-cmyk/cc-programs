-- Route turtle saved job state checks (state/route/job.dat): its shape and whether its
-- step path still fits the resolved steps. route_job resumes only a state that passes
-- both; the fingerprint check (job changed) is route_job's.
local route_util = require("src.lib.route_util")
local route_library = require("src.lib.route_library")
local route_shapes = require("src.lib.route_shapes")
local route_supply = require("src.lib.route_supply")

local M = {}

local SLOTS = route_util.SLOTS
local isInt = route_util.isInt
local validPose = route_library.validPose

local function slotCounts(v)
  if type(v) ~= "table" then
    return false
  end
  for k, n in pairs(v) do
    if not (isInt(k) and k >= 1 and k <= SLOTS and isInt(n) and n >= 0) then
      return false
    end
  end
  return true
end

-- A table keyed by levels 1.. whose values pass ok.
local function levels(t, ok)
  if type(t) ~= "table" then
    return false
  end
  for k, v in pairs(t) do
    if not (isInt(k) and k >= 1 and ok(v)) then
      return false
    end
  end
  return true
end

local function validSnap(v)
  if type(v) ~= "table" or type(v.at) ~= "number" or type(v.blocks) ~= "table" then
    return false
  end
  for dir, name in pairs(v.blocks) do
    if type(dir) ~= "string" or type(name) ~= "string" then
      return false
    end
  end
  return true
end

local function validPath(path)
  if type(path) ~= "table" or #path == 0 then
    return false
  end
  return levels(path, function(i)
    return isInt(i) and i >= 1
  end)
end

-- True for a well-formed saved job state of version.
function M.valid(st, version)
  return type(st) == "table" and st.v == version and type(st.job) == "string" and type(st.inputs) == "table"
    and validPath(st.path) and type(st.startedAt) == "number" and type(st.run) == "string"
    and levels(st.rounds, function(n)
      return isInt(n) and n >= 0
    end)
    and levels(st.snaps, validSnap)
    and levels(st.branch, function(b)
      return b == "then" or b == "else"
    end)
    and (st.patternStep == nil or (isInt(st.patternStep) and st.patternStep >= 1))
    and (st.shape == nil or route_shapes.validProgress(st.shape))
    and (st.before == nil or (type(st.before) == "table" and isInt(st.before.count)
      and (st.before.items == nil or type(st.before.items) == "table")
      and (st.before.block == nil or type(st.before.block) == "string")))
    and (st.at == nil or validPose(st.at)) and (st.stopAt == nil or validPose(st.stopAt)) and (st.fingerprint == nil or type(st.fingerprint) == "string")
    and (st.take == nil or (type(st.take) == "table" and slotCounts(st.take.aside) and slotCounts(st.take.snap)))
    and (st.trip == nil or route_supply.validTrip(st.trip))
    and (st.paused == nil or st.paused == true)
    and (st.fresh == nil or st.fresh == "step" or st.fresh == "pattern")
end

-- True when every saved index exists, and every level above the last is a repeat with its
-- round counter and snapshot, an if with its branch, or a call.
function M.pathFits(st, steps)
  local list = steps
  for d, i in ipairs(st.path) do
    local s = type(list) == "table" and list[i]
    if not s then
      return false
    end
    if d < #st.path then
      if s.k == "repeat" then
        if st.rounds[d] == nil or st.snaps[d] == nil then
          return false
        end
        list = s.steps
      elseif s.k == "if" then
        if st.branch[d] == nil then
          return false
        end
        list = st.branch[d] == "then" and s.steps or s.elseSteps
      elseif s.k == "call" then
        list = s.steps
      else
        return false
      end
    end
  end
  return true
end

return M
