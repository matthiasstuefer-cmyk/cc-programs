-- tree_farm.chop_column: the column family chop (birch, spruce 1x1, jungle 1x1). Spec: "Chop routines",
-- "Column family", "Leaf cutting", "Saved state and recovery".
--
-- run(rig, state) -> "done" | "cap_reached" | "low_fuel" | "inventory_full" | "blocked"
--   (or, passed through from the rig with nothing done because the pose cannot be trusted:
--    "unknown_pose" | "pending_recovery" | "save_failed")
-- Start: turtle at home facing the tree. Every status other than the pose ones leaves the turtle at home
-- facing the tree (via the recorded path) and state.chop saved, so run can be called again:
--   "done"           the whole trunk is cut; chop.mode = "done" (a further run returns "done" at once; the
--                    caller clears state.chop before the next tree).
--   "cap_reached"    the move cap (rig:cap()) stopped it; "low_fuel" the in-tree fuel rule did, no log to burn.
--   "inventory_full" no free slot before a log; deliver, then run again: it climbs through the cleared cells.
--   "blocked"        a block that is not a species log or a leaf is in front of the trunk, in the cleared
--                    column, or in the way home (chest, stone, foreign log, any sapling): never dug.
-- Moves 2h without leaf cutting: forward, h-1 up, h-1 down, back.
--
-- state.chop fields written here (the rig owns path, moves, pendingStep):
--   mode   "ascend" | "descend" | "home" | "done"
--   reached  highest trunk level whose log is dug (-1 before the base log); set before the move into it, so
--            a run after a reboot climbs through the cleared cells without expecting a log
--   top    top log level (set when the ascent ends); level  the level the descent continues at after a trip
--   leaves true when the sapling reserve was below saplingMin at chop start; reserve  that count
--   leafMoves, leafDigs  per-tree counters for the caps in tree_farm.saplings
--   trip   true from an "inventory_full" stop until the next log is dug: the moves home and the climb back
--          through the cleared cells are counted in chop.tripMoves (rig) and do not count toward the cap
--          (it guards one chop against running away, not deliveries); they still cost fuel and obey the fuel rule
-- Leaf cutting runs on the descent only, in the top record.leafBand levels, while chop.leaves holds. If the
-- inventory has no free slot during the descent the sweep is dropped (nothing is left to lose by going on).
local inventory = require("tree_farm.inventory")
local saplings = require("tree_farm.saplings")
local common = require("tree_farm.chop_common")

local M = {}

local atHome, advance, walkHome, abort = common.atHome, common.advance, common.walkHome, common.abort
local noRoomFor, stopForDelivery = common.noRoomFor, common.stopForDelivery

local function onColumn(c)
  return c.f == 1 and c.r == 0 and c.y >= 0
end

-- From home: faces the tree, clears whatever leaf or log is in front, steps into the trunk column and climbs
-- through already cleared cells up to level target. Returns nil or a status.
local function enter(rig, target)
  rig:turnTo("front")
  if rig:safeDig("front") == "blocked" then
    return "blocked"
  end
  local ok, why = advance(rig, "forward", "front")
  if not ok then
    return abort(rig, why)
  end
  while rig:cell().y < target do
    if rig:safeDig("up") == "blocked" then
      return abort(rig, "blocked")
    end
    ok, why = advance(rig, "up", "up")
    if not ok then
      return abort(rig, why)
    end
  end
end

local function ascend(rig, chop)
  local turtle = rig.turtle
  if atHome(rig:cell()) then
    rig:turnTo("front")
    local found, info = turtle.inspect()
    if noRoomFor(rig, found, info) then
      chop.trip = true
      rig.saveState()
      return "inventory_full" -- at home already
    end
    -- intent first: a reboot right after the dig must not forget that level 0 is cleared
    chop.reached = math.max(chop.reached, 0)
    rig.saveState()
    if rig:safeDig("front") == "blocked" then
      return "blocked"
    end
    local ok, why = advance(rig, "forward", "front")
    if not ok then
      return abort(rig, why)
    end
  end
  while true do
    local y = rig:cell().y
    local found, info = turtle.inspectUp()
    if found and rig:isLog(info) then
      if noRoomFor(rig, found, info) then
        return stopForDelivery(rig, chop)
      end
      chop.trip = nil -- the climb back is over: this is new work
      chop.reached = math.max(chop.reached, y + 1) -- intent first, see above
      rig.saveState()
      if rig:safeDig("up") ~= "dug" then
        return abort(rig, "blocked")
      end
    elseif y < chop.reached then
      if rig:safeDig("up") == "blocked" then -- cleared before: only a leaf may have grown back
        return abort(rig, "blocked")
      end
    else
      chop.mode, chop.top, chop.level = "descend", y, y
      chop.trip = nil
      rig.saveState()
      return nil
    end
    local ok, why = advance(rig, "up", "up")
    if not ok then
      return abort(rig, why)
    end
  end
end

local function descend(rig, chop)
  if atHome(rig:cell()) then
    local status = enter(rig, chop.level)
    if status then
      return status
    end
  end
  local band = rig.record.leafBand
  while true do
    local y = rig:cell().y
    if chop.leaves and y >= chop.top - band + 1 then
      if inventory.scan(rig.turtle).free == 0 then
        chop.leaves = false -- no room for what the leaves drop: the sweep is optional, going home is not
      else
        local ok = saplings.cutLeaves(rig, rig.state, "column")
        if ok == false then
          return abort(rig, "blocked")
        end
      end
    end
    if y == 0 then
      chop.mode = "home"
      rig.saveState()
      return nil
    end
    chop.level = y - 1
    local ok, why = advance(rig, "down", "down")
    if not ok then
      return abort(rig, why)
    end
  end
end

function M.run(rig, state)
  if state ~= rig.state then
    error("chop_column.run: state must be the rig's state", 2)
  end
  local chop = state.chop
  if chop.mode == "done" then
    return "done"
  end
  if chop.mode == nil then
    chop.mode = "ascend"
    chop.reached = -1
    common.startLeaves(rig, chop)
    rig.saveState()
  end
  local c = rig:cell()
  if not c then
    return "unknown_pose"
  end
  if not (atHome(c) or onColumn(c)) then
    local bad = walkHome(rig) -- mid-arm after a reboot: start again from home
    if bad then
      return bad
    end
  end
  while true do
    local status
    if chop.mode == "ascend" then
      status = ascend(rig, chop)
    elseif chop.mode == "descend" then
      status = descend(rig, chop)
    elseif chop.mode == "home" then
      status = walkHome(rig)
      if not status then
        chop.mode = "done"
        rig.saveState()
        return "done"
      end
    else
      error("chop_column.run: unknown mode " .. tostring(chop.mode), 2)
    end
    if status then
      return status
    end
  end
end

return M
