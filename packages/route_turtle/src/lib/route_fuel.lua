-- Route turtle fuel estimates: moves a resolved step list still needs (paths over the map,
-- pattern moves, shape plans), and path lengths for supply/deposit trips. Works on the
-- resolved steps route_library.prepare returns: goto goals and called jobs are already
-- filled in. Requires no route_library or route_job (no cycle).
local route_path = require("src.lib.route_path")
local route_pose = require("src.lib.route_pose")
local route_shapes = require("src.lib.route_shapes")
local route_util = require("src.lib.route_util")

local M = {}
-- Repeat rounds an estimate may simulate one by one, shared by all nesting levels; rounds
-- past it count as the dearest round seen. Start-independent bodies need no simulation.
M.ROUND_BUDGET = 256

local copy = route_util.copy
local MOVES = { forward = true, back = true, up = true, down = true }
-- Steps holding nested step lists.
local NESTED = { ["repeat"] = true, ["if"] = true, call = true }

-- Path estimates kept per map version (route_map counts every change), at most this many.
M.PATH_CACHE_MAX = 64

-- Moves of the shortest path from pose `from` to goal: known cells first, then through
-- unknown cells. nil, why when there is none. Cached on the map per (from, goal) until the
-- map changes (failures are not cached), so a job that checks its fuel before every step (a watch loop polling a
-- condition) does no path search while nothing moves. A blocked mark that expires changes
-- no version: the cached estimate is then at most too high, never too low.
function M.pathMoves(map, from, goal, now)
  local cache
  if type(map.version) == "function" then
    cache = map.pathCache
    if not cache or cache.version ~= map:version() or cache.n >= M.PATH_CACHE_MAX then
      cache = { version = map:version(), n = 0, entries = {} }
      map.pathCache = cache
    end
  end
  local key = cache and (from.x .. "," .. from.y .. "," .. from.z .. "," .. tostring(from.f) .. ">" .. goal.x .. ","
    .. goal.y .. "," .. goal.z .. "," .. tostring(goal.f))
  local hit = cache and cache.entries[key]
  if hit then
    return hit
  end
  local r, why = route_path.find(map, from, goal, { now = now })
  if not r then
    r, why = route_path.find(map, from, goal, { now = now, allowUnknown = true })
  end
  if not r then
    return nil, why -- not cached: an expiring block mark may open a path without a change
  end
  if cache then
    cache.entries[key] = r.moves
    cache.n = cache.n + 1
  end
  return r.moves
end

-- The goal pose of a goto or refuel-at-place step.
function M.goal(lib, s)
  return s.goal or lib.places[s.place]
end

local samePose = route_util.samePose
-- Forward vector per facing; the right vector of facing f is the forward of f + 1.
local VEC = route_util.VEC

-- Steps whose moves or end pose depend on where they start in dock axes (travel to a
-- place, a pattern at its place, shapes and blueprints with their own plans).
local ABSOLUTE = { ["goto"] = true, pattern = true }

-- True when a list (nested lists included) holds only start-independent steps: every round
-- of a repeat over it then costs the same and moves the turtle by the same rigid step.
local function relative(list)
  for _, s in ipairs(list or {}) do
    if ABSOLUTE[s.k] or route_shapes.KINDS[s.k] or (s.k == "refuel" and s.place)
      or not relative(s.steps) or not relative(s.elseSteps) then
      return false
    end
  end
  return true
end

-- One round as a rigid step: the move from `from` to `to` in from's own axes.
local function roundStep(from, to)
  local dx, dz, fw, rt = to.x - from.x, to.z - from.z, VEC[from.f], VEC[(from.f + 1) % 4]
  return { fw = dx * fw.x + dz * fw.z, rt = dx * rt.x + dz * rt.z, up = to.y - from.y, turn = (to.f - from.f) % 4 }
end

local function applyStep(p, st)
  local fw, rt = VEC[p.f], VEC[(p.f + 1) % 4]
  return { x = p.x + st.fw * fw.x + st.rt * rt.x, y = p.y + st.up, z = p.z + st.fw * fw.z + st.rt * rt.z,
    f = (p.f + st.turn) % 4 }
end

-- p after k rounds of st, in O(1): whole cycles (back to the same facing) add a fixed
-- displacement, the rest are applied one by one (at most 3).
local function applyRounds(p, st, k)
  local period = st.turn == 0 and 1 or st.turn == 2 and 2 or 4
  local cycle = p
  for _ = 1, period do
    cycle = applyStep(cycle, st)
  end
  local q = math.floor(k / period)
  local out = { x = p.x + q * (cycle.x - p.x), y = p.y + q * (cycle.y - p.y), z = p.z + q * (cycle.z - p.z), f = p.f }
  for _ = 1, k - q * period do
    out = applyStep(out, st)
  end
  return out
end

local listMoves

-- k more rounds of repeat s starting at `from`. first: a round already estimated from
-- `from` ({ moves, start, finish }), when known. A start-independent body takes the closed
-- form (moves per round x k, end pose by the rigid step); any other body is simulated
-- round by round from the shared budget c.sims; past the budget the rest count as the
-- dearest round seen (end pose: the last simulated). Returns moves, end pose, stopped.
local function rounds(c, s, from, k, first)
  if k <= 0 then
    return 0, from, false
  end
  if not first then
    local moves, finish, stopped = listMoves(c, s.steps, from, 1, 1)
    if not moves or stopped then
      return moves, finish, stopped
    end
    local rest, endPose, restStopped = rounds(c, s, finish, k - 1, { moves = moves, start = from, finish = finish })
    if not rest then
      return nil, endPose
    end
    return moves + rest, endPose, restStopped
  end
  if relative(s.steps) then
    return first.moves * k, applyRounds(first.finish, roundStep(first.start, first.finish), k), false
  end
  local total, cur, dearest = 0, first.finish, first.moves
  for done = 1, k do
    if c.sims <= 0 then
      return total + dearest * (k - done + 1), cur, false
    end
    c.sims = c.sims - 1
    local moves, finish, stopped = listMoves(c, s.steps, cur, 1, 1)
    if not moves then
      return nil, finish
    end
    total = total + moves
    if stopped then
      return total, finish, true
    end
    if samePose(finish, cur) then -- a round that ends where it starts repeats exactly
      return total + moves * (k - done), cur, false
    end
    cur, dearest = finish, math.max(dearest, moves)
  end
  return total, cur, false
end

-- Moves for steps i.. of a list (pattern or shape from step j), stopping after a refuel
-- step when c.stop. A shape ends at route_shapes.endPose (its start, or a blueprint's
-- end). A move step counts 1 (a turn 0) and moves the pose. A repeat with maxRounds counts
-- every round (rounds), one with only untilCond one round; an if counts its longer
-- branch, a call its job. c: { lib, map, now, stop, sims }. Returns total, end pose,
-- stopped, or nil, err.
function listMoves(c, steps, from, i, j)
  if c.probe then
    c.probe.calls = c.probe.calls + 1 -- tests bound the work of an estimate with it
  end
  local lib = c.lib
  local cur, total = copy(from), 0
  for n = i, #steps do
    local s = steps[n]
    if s.k == "goto" or (s.k == "refuel" and s.place) then
      local goal = M.goal(lib, s)
      local moves, why = M.pathMoves(c.map, cur, goal, c.now)
      if not moves then
        return nil, tostring(why) .. " to " .. tostring(s.place or "world goal")
      end
      local f = goal.f or cur.f -- a goal without a facing keeps the one the turtle has
      total, cur = total + moves, copy(goal)
      cur.f = f
    elseif s.k == "pattern" then
      local pat = lib.patterns[s.name]
      local first = n == i and j or 1
      if first == 1 then
        cur = copy(lib.places[pat.place])
      end
      for m = first, #pat.steps do
        local op = pat.steps[m].k == "move" and pat.steps[m].op
        if op then
          total = total + (MOVES[op] and 1 or 0)
          cur = route_pose.nextPose(cur, op)
        end
      end
    elseif s.k == "move" then
      total = total + (MOVES[s.op] and 1 or 0)
      cur = route_pose.nextPose(cur, s.op)
    elseif route_shapes.KINDS[s.k] then
      local prog = n == i and type(j) == "table" and j or nil -- progress on resume
      total = total + route_shapes.estimate(s, prog or (n == i and j) or 1, cur)
      cur = route_shapes.endPose(s, prog and prog.start or cur)
    elseif NESTED[s.k] then
      local start, best, bestEnd, bestStop = cur, nil, cur, false
      for _, list in ipairs({ s.steps, s.k == "if" and s.elseSteps or {} }) do
        local moves, endPose, stopped = listMoves(c, list, start, 1, 1)
        if not moves then
          return nil, endPose
        end
        if best == nil or moves > best then
          best, bestEnd, bestStop = moves, endPose, stopped
        end
      end
      total, cur = total + best, bestEnd
      if bestStop then
        return total, cur, true
      end
      if s.k == "repeat" and type(s.maxRounds) == "number" and s.maxRounds > 1 then
        local more, endPose, stopped = rounds(c, s, cur, s.maxRounds - 1, { moves = best, start = start, finish = bestEnd })
        if not more then
          return nil, endPose
        end
        total, cur = total + more, endPose
        if stopped then
          return total, cur, true
        end
      end
    end
    if c.stop and s.k == "refuel" then
      return total, cur, true
    end
  end
  return total, cur, false
end

-- Moves to finish the job from inside nested lists. frames, outermost first:
-- { steps = list, i = index, rounds = finished rounds }: the innermost runs from its
-- index (pattern from step j); each outer one finishes the repeat at its index (the rounds
-- after the current one, when it has maxRounds and rounds is known), then continues after
-- it. Every call shares one simulation budget of M.ROUND_BUDGET rounds. probe (tests):
-- { calls = 0 } counts the list walks.
function M.remainingMovesAt(lib, map, frames, from, j, stopAtRefuel, now, probe)
  local c = { lib = lib, map = map, now = now, stop = stopAtRefuel, sims = M.ROUND_BUDGET, probe = probe }
  local cur, total = from, 0
  for n = #frames, 1, -1 do
    local fr = frames[n]
    local inner = n == #frames
    if not inner then
      local s = fr.steps[fr.i]
      if s and s.k == "repeat" and type(s.maxRounds) == "number" and type(fr.rounds) == "number" then
        local more, endPose, stopped = rounds(c, s, cur, s.maxRounds - fr.rounds - 1, nil)
        if not more then
          return nil, endPose
        end
        total, cur = total + more, endPose
        if stopped then
          break
        end
      end
    end
    local moves, endPose, stopped = listMoves(c, fr.steps, cur, inner and fr.i or fr.i + 1, inner and j or 1)
    if not moves then
      return nil, endPose
    end
    total, cur = total + moves, endPose
    if stopped then
      break
    end
  end
  return total
end

function M.remainingMoves(lib, map, steps, from, i, j, stopAtRefuel, now, probe)
  return M.remainingMovesAt(lib, map, { { steps = steps, i = i } }, from, j, stopAtRefuel, now, probe)
end

return M
