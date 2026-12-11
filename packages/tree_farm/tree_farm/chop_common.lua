-- tree_farm.chop_common: the pieces the chop routines share (tree_farm.chop_column, tree_farm.chop_follow):
-- bounded moves that dig a leaf or species log in the way, the walk home along the recorded path, the
-- inventory-full stop and the per-tree leaf-sweep state. Spec: "Chop routines" (common rules), "Saved state".
local inventory = require("tree_farm.inventory")
local saplings = require("tree_farm.saplings")

local M = {}

local MAX_TRIES = 3
-- statuses the rig gives that mean the turtle cannot be walked home
M.POSE = { unknown_pose = true, pending_recovery = true, save_failed = true }
-- statuses that stop a routine without being a failure of the move itself
M.STOPS = { low_fuel = true, cap_reached = true }
local POSE, STOPS = M.POSE, M.STOPS

function M.atHome(c)
  return c.f == 0 and c.r == 0 and c.y == 0
end

-- One move with a bounded retry that digs a leaf or species log in the way. true | false, reason where the
-- reason is a stop status, a pose status or "blocked".
function M.advance(rig, op, dir)
  local reason
  for _ = 1, MAX_TRIES do
    local ok
    ok, reason = rig:step(op)
    if ok then
      return true
    end
    if STOPS[reason] or POSE[reason] then
      return false, reason
    end
    if dir == nil or rig:safeDig(dir) == "blocked" then
      return false, "blocked"
    end
  end
  return false, "blocked"
end

-- Walks home along the recorded path and faces the tree. Returns nil, or the status when that fails.
function M.walkHome(rig)
  local path = rig.state.chop.path
  local entry = path[#path]
  if #path == 1 and entry.op == "forward" and rig:face(entry.f) and rig:step("back") then
    -- the normal way: back into home, as the spec says
  else
    local ok, why = rig:goHome()
    if not ok then
      return POSE[why] and why or "blocked"
    end
  end
  local ok, why = rig:turnTo("front")
  if not ok then
    return POSE[why] and why or "blocked"
  end
end

-- Stops the routine: home, then the status (or what stopped it going home).
function M.abort(rig, status)
  if POSE[status] then
    return status
  end
  return M.walkHome(rig) or status
end

-- true when a log is at the inspect target and the inventory cannot take it: no free slot and no partial
-- stack of the same item
function M.noRoomFor(rig, found, info)
  if not (found and rig:isLog(info)) then
    return false
  end
  local scan = inventory.scan(rig.turtle)
  if scan.free > 0 then
    return false
  end
  for slot = 1, scan.size do
    local s = scan.slots[slot]
    if s and s.name == info.name and rig.turtle.getItemSpace(slot) > 0 then
      return false
    end
  end
  return true
end

-- Stops for a delivery: the moves home (and the climb back on the next run, until the next log is dug) are
-- trip moves, which do not count toward the per-tree cap (see the rig header).
function M.stopForDelivery(rig, chop)
  chop.trip = true
  rig.saveState()
  return M.abort(rig, "inventory_full")
end

-- The per-tree leaf-sweep state, set once when a chop starts: counters for the caps in tree_farm.saplings,
-- the sapling reserve at the start and whether the reserve rule asks for leaves.
function M.startLeaves(rig, chop)
  local scan = inventory.scan(rig.turtle)
  chop.leafMoves = 0
  chop.leafDigs = 0
  chop.reserve = inventory.saplings(scan, rig.record)
  chop.leaves = saplings.needsLeaves(scan, rig.record, rig.cfg, rig.size, rig)
end

return M
