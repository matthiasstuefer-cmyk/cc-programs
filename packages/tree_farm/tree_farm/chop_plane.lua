-- tree_farm.chop_plane: the plane family chop (spruce 2x2). Spec: "Chop routines" / "Plane family",
-- "Leaf cutting in the plane family", "Saved state and recovery".
--
-- run(rig, state) -> "done" | "cap_reached" | "low_fuel" | "inventory_full" | "blocked"
--   (or, passed through from the rig with nothing done because the pose cannot be trusted:
--    "unknown_pose" | "pending_recovery" | "save_failed")
-- Start: turtle at home facing the tree. Every status other than the pose ones leaves the turtle at home
-- facing the tree and state.chop saved, so run can be called again (same statuses as tree_farm.chop_column).
--
-- Cells, in the home frame of the rig (logical: with plane = "left" the rig mirrors every side and cell().r):
-- the ring A (f1,r0) -> C (f2,r0) -> D (f2,r1) -> B (f1,r1) -> A, ring index 0..3. The turtle enters A through
-- the dig in front of home, walks the ring (three dig+move steps a level, so all four columns are cut from
-- inside the plane), digs up and climbs, and after the top level goes down in the cell it stands in, walks the
-- ring back to A and steps back into home. The ring direction continues across levels.
--
-- Level cycle in detail:
--   - ring step: the next ring cell must hold a log (dug, entered). A cell without a log (air, leaf) means the
--     trunk ends on this level: the level is "thin" and its ring walk stops (a giant spruce ends in one log,
--     so the last level costs no moves). A foreign block there: "blocked", never dug.
--   - top test, at the end of a full level or on a thin one: a log above the cursor cell is climbed (digUp,
--     up). On a full level whose cursor has none, up to 3 probe moves around the ring (the cells are open)
--     look for a log above; none means the top is reached. A thin level never probes.
--   - assumes a giant spruce: every level has four logs and only the final top log may be single. A dark oak
--     record on a plane would need the thin-level limbsLeft count first.
--   - known limit: a thin level whose log continues elsewhere in the ring (not above the cursor) is not
--     followed (no limbsLeft count): not possible for the giant spruce, a dark oak concern (v2).
--   - moves: 1 (entry) + 3 per full level + 1 per climb + the probes (3 at most, spruce needs them only
--     once) + the same climbs down + the ring back (2 at most) + 1 (home): at most 5h+3 for h levels.
--
-- state.chop fields written here (the rig owns path, moves, pendingStep):
--   mode   "ascend" | "descend" | "done"
--   cur    { k = ring index, y = level } the last cell the turtle was seen in and that is cleared: the cell a run
--          returns to after a stop or a reboot (home -> A -> ring walk at level 0 -> up, all cleared cells)
--   left   ring steps still to do on the level of cur;  thin  the level has no more logs for the ring walk
--   probes probe moves used on this level;  next  "enter" | "ring" | "up": the dig already decided and saved
--          before it is made, so a run after a crash redoes it without testing the (now dug) cell again
--   leaves, reserve, leafMoves, leafDigs, trip: as in tree_farm.chop_column (leaf mode only below
--          cfg.saplingMin2x2; the digs are limited to 80 per tree and the faces are the two outward ones of
--          the cell the turtle stands in; no moves)
-- Before any stop the recorded path is replaced by the short route to cur (entry, ring walk at level 0, ups):
-- the rig walks it home. A direct descent leaves the path non-minimal, so home is reached with rig:settleHome().
local inventory = require("tree_farm.inventory")
local saplings = require("tree_farm.saplings")
local common = require("tree_farm.chop_common")

local M = {}

local atHome, advance, walkHome = common.atHome, common.advance, common.walkHome
local noRoomFor = common.noRoomFor
local POSE = common.POSE

-- ring cells by index 0..3 (stored 1..4)
local RING = { { f = 1, r = 0 }, { f = 2, r = 0 }, { f = 2, r = 1 }, { f = 1, r = 1 } }
-- side to walk from ring index i to i+1
local NEXT = { "front", "right", "back", "left" }
local OPPOSITE = { front = "back", back = "front", left = "right", right = "left" }
-- the two outward faces of ring cell i
local OUT = { { "back", "left" }, { "front", "left" }, { "front", "right" }, { "back", "right" } }

local function nextSide(k)
  return NEXT[k + 1]
end

-- the side that leads from ring index `from` to the adjacent ring index `to`
local function sideBetween(from, to)
  if to == (from + 1) % 4 then
    return nextSide(from)
  end
  return OPPOSITE[nextSide(to)]
end

-- ring route from index 0 to k with the fewest moves: list of ring indexes to enter
local function route(k)
  if k == 0 then
    return {}
  elseif k == 3 then
    return { 3 }
  end
  local r = {}
  for i = 1, k do
    r[#r + 1] = i
  end
  return r
end

-- The path home as the rig records it, for the cell cur: entry, ring walk at level 0, ups.
local function canonicalPath(rig, cur)
  local path = { { op = "forward", f = rig:facingOf("front") } }
  local from = 0
  for _, k in ipairs(route(cur.k)) do
    path[#path + 1] = { op = "forward", f = rig:facingOf(sideBetween(from, k)) }
    from = k
  end
  for _ = 1, cur.y do
    path[#path + 1] = { op = "up" }
  end
  return path
end

-- Replaces the recorded path by the short route when the turtle really stands in cur.
local function compress(rig, chop)
  local cur = chop.cur
  if not cur or chop.pendingStep then
    return
  end
  local c = rig:cell()
  local ring = RING[cur.k + 1]
  if c and c.f == ring.f and c.r == ring.r and c.y == cur.y then
    chop.path = canonicalPath(rig, cur)
    rig.saveState()
  end
end

-- Stops the routine: short path, then home (see tree_farm.chop_common.abort).
local function stop(rig, chop, status)
  if POSE[status] then
    return status
  end
  compress(rig, chop)
  return common.abort(rig, status)
end

local function stopForDelivery(rig, chop)
  chop.trip = true
  rig.saveState()
  return stop(rig, chop, "inventory_full")
end

-- One move to the adjacent ring cell `to` (turn, move through advance). Returns true | false, reason.
-- `probing` counts the move as a probe, saved together with the new cursor (a probe counted before its move
-- would be lost by a crash in between and the resumed run would probe one cell fewer).
local function ringMove(rig, chop, to, probing)
  local ok, why = rig:turnTo(sideBetween(chop.cur.k, to))
  if not ok then
    return false, why
  end
  ok, why = advance(rig, "forward", "front")
  if not ok then
    return false, why
  end
  chop.cur.k = to
  if probing then
    chop.probes = chop.probes + 1
  end
  rig.saveState()
  return true
end

-- From home to the cell cur through cleared cells. Returns nil or a status.
local function navigate(rig, chop)
  chop.trip = true -- the way back over cleared cells is not new work (see the rig header)
  rig.saveState()
  rig:turnTo("front")
  local ok, why = advance(rig, "forward", "front")
  if not ok then
    return common.abort(rig, why)
  end
  local target = chop.cur
  chop.cur = { k = 0, y = 0 }
  for _, k in ipairs(route(target.k)) do
    ok, why = ringMove(rig, chop, k)
    if not ok then
      chop.cur = { k = chop.cur.k, y = 0 }
      return stop(rig, chop, why)
    end
  end
  for _ = 1, target.y do
    ok, why = advance(rig, "up", "up")
    if not ok then
      return stop(rig, chop, why)
    end
    chop.cur.y = chop.cur.y + 1
  end
  chop.cur = target
  return nil
end

-- Leaf cutting on the outward faces of the cell the turtle stands in. Returns nil or a status.
local function visit(rig, chop)
  if not chop.leaves then
    return nil
  end
  local ok = saplings.cutOutward(rig, rig.state, OUT[chop.cur.k + 1])
  if ok == false then
    return stop(rig, chop, "blocked")
  end
  return nil
end

-- A log at the inspected target the turtle cannot take: stop for a delivery. Returns a status or nil.
local function roomOrStop(rig, chop, found, info)
  if noRoomFor(rig, found, info) then
    return stopForDelivery(rig, chop)
  end
end

-- From home: dig into A. Returns nil or a status.
local function enter(rig, chop)
  rig:turnTo("front")
  if chop.next ~= "enter" then
    local found, info = rig.turtle.inspect()
    local status = roomOrStop(rig, chop, found, info)
    if status then
      return status
    end
    chop.trip = nil
    chop.next = "enter"
    rig.saveState()
  end
  if rig:safeDig("front") == "blocked" then
    chop.next = nil
    rig.saveState()
    return "blocked"
  end
  local ok, why = advance(rig, "forward", "front")
  if not ok then
    return stop(rig, chop, why)
  end
  chop.cur = { k = 0, y = 0 }
  chop.left, chop.thin, chop.probes, chop.next = 3, nil, 0, nil
  rig.saveState()
  return visit(rig, chop)
end

-- One climb in the cell of cur. Returns nil or a status.
local function climb(rig, chop)
  if rig:safeDig("up") == "blocked" then
    chop.next = nil
    rig.saveState()
    return stop(rig, chop, "blocked")
  end
  local ok, why = advance(rig, "up", "up")
  if not ok then
    return stop(rig, chop, why)
  end
  chop.cur.y = chop.cur.y + 1
  chop.left, chop.thin, chop.probes, chop.next = 3, nil, 0, nil
  rig.saveState()
  return visit(rig, chop)
end

-- One ring step on the level of cur. Returns nil or a status.
local function ringStep(rig, chop)
  local k = chop.cur.k
  rig:turnTo(nextSide(k))
  if rig:safeDig("front") == "blocked" then
    chop.next = nil
    rig.saveState()
    return stop(rig, chop, "blocked")
  end
  local ok, why = advance(rig, "forward", "front")
  if not ok then
    return stop(rig, chop, why)
  end
  chop.cur.k = (k + 1) % 4
  chop.left = chop.left - 1
  chop.next = nil
  rig.saveState()
  return visit(rig, chop)
end

-- Up to 3 probe moves around the ring looking for a log above. Returns "found" | "none" or a status.
local function probe(rig, chop)
  local turtle = rig.turtle
  while chop.probes < 3 do
    local ok, why = ringMove(rig, chop, (chop.cur.k + 1) % 4, true)
    if not ok then
      return stop(rig, chop, why)
    end
    local found, info = turtle.inspectUp()
    if found and rig:isLog(info) then
      return "found"
    end
  end
  return "none"
end

local function ascend(rig, chop)
  local turtle = rig.turtle
  if chop.cur == nil then
    local status = enter(rig, chop)
    if status then
      return status
    end
  end
  while true do
    local status
    if chop.next == "up" then
      status = climb(rig, chop)
    elseif chop.next == "ring" then
      status = ringStep(rig, chop)
    else
      local k = chop.cur.k
      if chop.left > 0 and not chop.thin then
        rig:turnTo(nextSide(k))
        local found, info = turtle.inspect()
        if found and rig:isLog(info) then
          status = roomOrStop(rig, chop, found, info)
          if not status then
            chop.trip = nil
            chop.next = "ring"
            rig.saveState()
            status = ringStep(rig, chop)
          end
        elseif found and not rig:isLeaf(info) and not rig:isEmptySpot(info) then
          return stop(rig, chop, "blocked")
        else
          chop.thin = true -- no log ahead: the trunk ends on this level
          rig.saveState()
        end
      else
        local found, info = turtle.inspectUp()
        local seen = found and rig:isLog(info)
        if not seen and not chop.thin then
          local result = probe(rig, chop)
          if result ~= "found" and result ~= "none" then
            return result
          end
          seen = result == "found"
          found, info = turtle.inspectUp()
        end
        if seen then
          status = roomOrStop(rig, chop, found, info)
          if not status then
            chop.trip = nil
            chop.next = "up"
            rig.saveState()
            status = climb(rig, chop)
          end
        else
          chop.mode = "descend"
          chop.next = nil
          rig.saveState()
          return nil
        end
      end
    end
    if status then
      return status
    end
  end
end

local function descend(rig, chop)
  while chop.cur.y > 0 do
    local ok, why = advance(rig, "down", "down")
    if not ok then
      return stop(rig, chop, why)
    end
    chop.cur.y = chop.cur.y - 1
    rig.saveState()
  end
  while chop.cur.k ~= 0 do
    local to = chop.cur.k == 2 and 1 or 0
    local ok, why = ringMove(rig, chop, to)
    if not ok then
      return stop(rig, chop, why)
    end
  end
  rig:turnTo("front")
  local ok, why = advance(rig, "back", nil)
  if not ok then
    return stop(rig, chop, why)
  end
  rig:settleHome()
  chop.mode = "done"
  chop.cur = nil
  rig.saveState()
  return nil
end

function M.run(rig, state)
  if state ~= rig.state then
    error("chop_plane.run: state must be the rig's state", 2)
  end
  local chop = state.chop
  if chop.mode == "done" then
    return "done"
  end
  if chop.mode == nil then
    chop.mode = "ascend"
    common.startLeaves(rig, chop)
    rig.saveState()
  end
  local c = rig:cell()
  if not c then
    return "unknown_pose"
  end
  if atHome(c) then
    rig:settleHome()
  else
    compress(rig, chop)
    local bad = walkHome(rig)
    if bad then
      return bad
    end
    rig:settleHome()
  end
  if chop.cur then
    local status = navigate(rig, chop)
    if status then
      return status
    end
  end
  while true do
    local status
    if chop.mode == "ascend" then
      status = ascend(rig, chop)
    elseif chop.mode == "descend" then
      status = descend(rig, chop)
      if not status then
        return "done"
      end
    else
      error("chop_plane.run: unknown mode " .. tostring(chop.mode), 2)
    end
    if status then
      return status
    end
  end
end

return M
