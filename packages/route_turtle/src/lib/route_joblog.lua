-- Route turtle job hooks for the transfer log (route_log): what a take/drop moved, per
-- item, and note steps. A log problem never stops the job; it is reported through
-- r.progress. Entries stay in memory until flush(), called once per finished step and at
-- the job end; the log is flushed before the job state's logged flag is saved, so a reboot
-- never logs a step twice.
local route_steps = require("src.lib.route_steps")
local route_util = require("src.lib.route_util")

local M = {}

local copy = route_util.copy
local poseNow = route_steps.poseNow
local save = route_steps.save
local samePose = route_util.samePose

-- A transfer log problem never stops the job, but is reported through progress.
local function logProblem(r, err)
  r.progress(r.st.path[1], "transfer log failed: " .. tostring(err), poseNow(r), copy(r.st.path))
end

local function logAdd(r, entry)
  if not r.log then
    return
  end
  entry.t, entry.job, entry.run = r.now(), r.st.job, r.st.run
  local ok, err = r.log:add(entry)
  if ok then
    r.logDirty = true
  else
    logProblem(r, err)
  end
end

-- Saves the log once per finished step (and at the job end), not per entry.
function M.flush(r)
  if r.log and r.logDirty then
    r.logDirty = false
    local ok, err = r.log:save()
    if not ok then
      logProblem(r, err or "save_failed")
    end
  end
end

-- "dir", or "place/dir" when the turtle stands on a library place.
local function where(r, dir)
  local p = poseNow(r)
  if p then
    for name, place in pairs(r.lib.places) do
      if samePose(p, place) then
        return name .. "/" .. dir
      end
    end
  end
  return dir
end

-- Logs what a finished take/drop moved, per item, once (logged survives a reboot).
function M.transfer(r, s)
  local before = r.st.before
  if not r.log or r.st.logged or not (before and type(before.items) == "table") then
    return true
  end
  local after = route_steps.countByName(r.ctx.turtle, s.item)
  local names = {}
  for name in pairs(after) do
    names[name] = true
  end
  for name in pairs(before.items) do
    names[name] = true
  end
  for name in pairs(names) do
    local moved = (after[name] or 0) - (before.items[name] or 0)
    if s.k == "drop" then
      moved = -moved
    end
    if moved > 0 then
      logAdd(r, { kind = s.k, item = name, count = moved, from = s.k == "take" and where(r, s.dir) or "turtle",
        to = s.k == "take" and "turtle" or where(r, s.dir) })
    end
  end
  M.flush(r) -- the log is on disk before logged is, so a reboot never logs twice
  r.st.logged = true
  return save(r)
end

M.where = where

-- Logs what a supply/deposit trip moved at a place: per item, the difference between
-- before and after ({ [name] = count }), as kind "take" (into the turtle) or "drop" (out
-- of it) toward dir, and saves the log at once.
function M.moved(r, kind, before, after, dir)
  local names, seen = {}, {}
  for _, t in ipairs({ before, after }) do
    for name in pairs(t) do
      if not seen[name] then
        seen[name] = true
        names[#names + 1] = name
      end
    end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local n = (after[name] or 0) - (before[name] or 0)
    n = kind == "drop" and -n or n
    if n > 0 then
      local at = where(r, dir)
      logAdd(r, { kind = kind, item = name, count = n, from = kind == "take" and at or "turtle", to = kind == "take" and "turtle" or at })
    end
  end
  M.flush(r)
end

-- Logs a cell a shape skipped (route_shapes saved it in progress first, so it is never
-- logged twice), and saves the log at once: skips are rare.
function M.skipped(r, cell)
  local name = cell.name
  logAdd(r, { kind = "skipped", item = route_util.validItem(name) and name or nil,
    from = cell.x .. "," .. cell.y .. "," .. cell.z, to = cell.reason })
  M.flush(r)
end

function M.note(r, s, resume)
  if not (resume and r.st.logged) then
    logAdd(r, { kind = "note", text = s.text })
    M.flush(r)
    r.st.logged = true
    return save(r)
  end
  return true
end

return M
