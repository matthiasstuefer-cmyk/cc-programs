-- tree_farm.chop_follow: the follow family chop (acacia, cherry; azalea later). Spec: "Chop routines",
-- "Follow family", "Leaf cutting", "Saved state and recovery".
--
-- run(rig, state) -> "done" | "cap_reached" | "low_fuel" | "inventory_full" | "blocked"
--   (or, passed through from the rig with nothing done because the pose cannot be trusted:
--    "unknown_pose" | "pending_recovery" | "save_failed")
-- Start: turtle at home facing the tree. Every status other than the pose ones leaves the turtle at home facing
-- the tree (via the recorded path) and state.chop saved, so run can be called again. The statuses mean what
-- they mean in tree_farm.chop_column; "done" also covers a documented leftover (state.chop.limbsLeft, below).
--
-- What it does, in order (cell = block position; the trunk base is the cell in front of home):
--   ascend   upRun; acacia: up to 3 times diagProbe (one cell sideways, a log above) and upRun again. A probe
--            enters air and leaves only; a log beside the trunk is a branch for the descent (see sideStep).
--   descend  down the recorded route, one cell at a time. In the top profile.scanLevels levels it looks at the 4
--            faces of the cell it stands in: cherry `branch`es into every face with a species log (up, forward or
--            down at each cell, at most BRANCH_CELLS = 14 cells, back by the recorded path); acacia follows the
--            second branch once ("limb": the face step, then up to 2 diagProbes outward and upRun).
--   home     back into home, facing the tree.
-- Assumptions: a log in an acacia probe cell (the second branch's first log) is found only by the descent's
-- face scan, so only within the top scanLevels (7) levels of the trunk; vanilla puts it at most 6 below the top.
-- The tests' recovery stub restores the whole pose after a crash in a turn: the position is never lost in a
-- turn, only the facing is undecidable.
-- Leaf cutting: as in the column family (tree_farm.saplings, mode "follow") from the cells of the trunk route in
-- the top leafBand levels, while chop.leaves holds. The cap is the species cap (94 / 92) and the sweep is not part
-- of it, so a sweep happens only while the cap keeps SWEEP_ROOM moves in reserve for the rest of the structure.
--
-- state.chop fields written here (the rig owns path, moves, tripMoves, pendingStep; chop_common the leaf counters):
--   mode     "ascend" | "descend" | "branch" | "home" | "done"
--   route    the INTENT: the moves from home to the cell the routine is going to stand in, as { op, f } entries like
--            the rig's path. An entry is appended and saved BEFORE the dig and the move into its cell, so a reboot
--            at any action never loses the unreachable upper part: a run first walks the rig's path back to the
--            common prefix with route and then along the rest of route, digging the leaves and species logs that are
--            still in those cells (the entry may or may not have been dug), then continues the phase from there.
--   shifts, shiftDir   acacia: shifts taken so far and the facing of the last one (the probe order starts there)
--   forkDone  acacia: the other fork of a trunk that shifts at its base was looked for (see descend)
--   top, trunk, descIdx   top log level; the whole ascent route; the descent's position in it (cell number)
--   branch   { base, dir, kind = "branch" | "limb" | "fork", shifts, shiftDir, peeked }: the excursion in progress; base is the
--            length of the trunk route at its start cell
--   branches excursions started (cherry: at most MAX_BRANCHES); limbDone: the acacia limb is finished
--   limbsLeft species logs that were seen and not taken: past the acacia limb's third log, past BRANCH_CELLS cells of
--            a cherry branch, or in a face once MAX_BRANCHES is used up. The routine still returns "done".
local inventory = require("tree_farm.inventory")
local saplings = require("tree_farm.saplings")
local common = require("tree_farm.chop_common")

local M = {}

M.MAX_SHIFTS = 3 -- acacia: diagonal steps of the trunk
M.LIMB_PROBES = 2 -- acacia second branch: diagProbes after its face step (3 logs)
M.BRANCH_CELLS = 14 -- cherry: cells of one branch
-- cherry excursions per tree. The spec says 2 branches; a staircase that climbs along the trunk is met again
-- one level lower by the face scan and counts as another excursion, so the bound is higher than the placer's 2.
M.MAX_BRANCHES = 8
M.SWEEP_ROOM = 40 -- cap moves kept for the structure while the leaf sweep runs (sweep arm = 8 moves)

-- Per species key. An unknown follow species gets the cherry kind (branches) with its scan depth.
local PROFILES = {
  acacia = { scanLevels = 7, shifts = M.MAX_SHIFTS, limb = true },
  cherry = { scanLevels = 6, shifts = 0, limb = false },
}
local DEFAULT_PROFILE = PROFILES.cherry

local POSE = common.POSE
local advance, abort, noRoomFor = common.advance, common.abort, common.noRoomFor

local DIR = { forward = "front", up = "up", down = "down" }
local INSPECT = { front = "inspect", up = "inspectUp", down = "inspectDown" }

-- Routes ------------------------------------------------------------------------------------------------------

local function same(a, b)
  return a.op == b.op and a.f == b.f
end

-- Entries are copied: a table that appears twice in the saved state (chop.trunk and chop.route) cannot be
-- written by textutils.serialize, so the state file would fail to save.
local function slice(route, n)
  local out = {}
  for i = 1, n do
    out[i] = { op = route[i].op, f = route[i].f }
  end
  return out
end

local function routeOf(chop)
  chop.route = chop.route or {}
  return chop.route
end

local function poseStatus(why)
  return POSE[why] and why or "blocked"
end

-- Digs what is in the entry's cell (a species log or a leaf; anything else is "blocked") and moves into it.
-- Returns nil or a status. A log is never dug without room for it: "inventory_full".
local function moveInto(rig, chop, e)
  local dir = DIR[e.op]
  if e.op == "forward" then
    local ok, why = rig:face(e.f)
    if not ok then
      return poseStatus(why)
    end
  end
  local found, info = rig.turtle[INSPECT[dir]]()
  if found and rig:isLog(info) then
    if noRoomFor(rig, found, info) then
      return "inventory_full"
    end
    if chop.trip then
      chop.trip = nil -- the climb back is over: this is new work
      rig.saveState()
    end
  end
  if rig:safeDig(dir) == "blocked" then
    return "blocked"
  end
  local ok, why = advance(rig, e.op, dir)
  if not ok then
    return why
  end
end

-- Appends the entry to the route, saves it (intent first), then moves into its cell. Returns nil or a status.
local function extend(rig, chop, e)
  local route = routeOf(chop)
  route[#route + 1] = e
  rig.saveState()
  return moveInto(rig, chop, e)
end

-- Brings the turtle to the end of `route`: back along the rig's path to the common prefix, then along the rest.
-- Returns nil or a status (the turtle may be anywhere on its path then; the caller goes home).
local function navigate(rig, chop, route)
  local path = chop.path
  local keep = 0
  while keep < #path and keep < #route and same(path[keep + 1], route[keep + 1]) do
    keep = keep + 1
  end
  if #path > keep then
    local ok, why = rig:unwind(keep)
    if not ok then
      return poseStatus(why)
    end
  end
  for i = keep + 1, #route do
    local status = moveInto(rig, chop, route[i])
    if status then
      return status
    end
  end
end

-- Stops the routine for `status`: a delivery stop when the inventory is full, else straight home.
local function finish(rig, chop, status)
  if status == "inventory_full" then
    return common.stopForDelivery(rig, chop)
  end
  return abort(rig, status)
end

-- Primitives (exported for tests; they write the route and return statuses without going home) -----------------

-- While the cell above is a species log: dig it and climb. Returns the logs taken, and a status when stopped.
function M.upRun(rig)
  local chop = rig.state.chop
  local n = 0
  while true do
    local found, info = rig.turtle.inspectUp()
    if not (found and rig:isLog(info)) then
      return n
    end
    local status = extend(rig, chop, { op = "up" })
    if status then
      return n, status
    end
    n = n + 1
  end
end

-- Moves one cell sideways into a cell that is air or a leaf. A species log there is not taken (the spec's
-- probe takes it): it is the start of the acacia's second branch, which the descent scan follows with its
-- face step, so a probe must not eat it. Returns "in" when the turtle stands there now, "skip" when the cell
-- holds anything else or cannot be entered, else a status.
local function sideStep(rig, chop, f)
  local ok, why = rig:face(f)
  if not ok then
    return poseStatus(why)
  end
  local found, info = rig.turtle.inspect()
  if found and not rig:isLeaf(info) and not rig:isEmptySpot(info) then
    return "skip"
  end
  local status = moveInto(rig, chop, { op = "forward", f = f })
  if status == "blocked" then
    return "skip"
  end
  return status or "in"
end

-- order: facings to try, in this order. For each: step sideways, look up; a species log above keeps the turtle in
-- that cell (the move is added to the route and counted in tally.shifts, tally.shiftDir) and returns true; else
-- the turtle steps back. Returns true | false, and a status when stopped. Costs 2 moves per failed facing.
function M.diagProbe(rig, order, tally)
  local chop = rig.state.chop
  local route = routeOf(chop)
  for _, f in ipairs(order) do
    local depth = #chop.path
    local top = chop.path[depth]
    -- the facing back toward the cell the turtle came from is no probe: the move would be the reverse of the
    -- last recorded one (it pops the path, e.g. onto home) and could not be undone by the path
    local result = "skip"
    if not (top and top.op == "forward" and (top.f + 2) % 4 == f) then
      result = sideStep(rig, chop, f)
    end
    if result == "in" then
      local found, info = rig.turtle.inspectUp()
      if found and rig:isLog(info) then
        route[#route + 1] = { op = "forward", f = f }
        if tally then
          tally.shifts = (tally.shifts or 0) + 1
          tally.shiftDir = f
        end
        rig.saveState()
        return true
      end
      local ok, why = rig:unwind(depth)
      if not ok then
        return false, poseStatus(why)
      end
    elseif result ~= "skip" then
      return false, result
    end
  end
  return false
end

local function probeOrder(first)
  local order = {}
  if first ~= nil then
    order[1] = first
  end
  for f = 0, 3 do
    if f ~= first then
      order[#order + 1] = f
    end
  end
  return order
end

-- The next cell of a branch from the current one: up, forward (dir), then down, whichever holds a species log;
-- never the reverse of the last move. Returns an entry or nil.
local function nextCell(rig, dir, last)
  local function log(inspect)
    local found, info = rig.turtle[inspect]()
    return found and rig:isLog(info)
  end
  if not (last and last.op == "down") and log("inspectUp") then
    return { op = "up" }
  end
  if rig:face(dir) and log("inspect") then
    return { op = "forward", f = dir }
  end
  if not (last and last.op == "up") and log("inspectDown") then
    return { op = "down" }
  end
end

-- Follows a branch from br.base (the trunk cell, a log in front when facing br.dir). Safe to call again after
-- a reboot with the turtle at the end of the route. Returns the cells cut so far, and a status when stopped.
local function followBranch(rig, chop, br, maxCells)
  local route = routeOf(chop)
  local cells = #route - br.base
  if cells == 0 then
    local found, info
    if rig:face(br.dir) then
      found, info = rig.turtle.inspect()
    end
    if not (found and rig:isLog(info)) then
      return 0
    end
    local status = extend(rig, chop, { op = "forward", f = br.dir })
    if status then
      return 1, status
    end
    cells = 1
  end
  while cells < maxCells do
    local e = nextCell(rig, br.dir, route[#route])
    if not e then
      return cells
    end
    local status = extend(rig, chop, e)
    if status then
      return cells + 1, status
    end
    cells = cells + 1
  end
  if nextCell(rig, br.dir, route[#route]) then
    chop.limbsLeft = (chop.limbsLeft or 0) + 1
    rig.saveState()
  end
  return cells
end

-- At a trunk cell with a species log in `dir` (a home-frame facing 0..3): takes the branch cell by cell (at
-- each cell a log up first, then forward, then down), at most maxCells cells, and comes back by the recorded
-- path. Returns the cells cut, and a status when stopped (the turtle is then still out on the branch).
function M.branch(rig, dir, maxCells)
  local chop = rig.state.chop
  local route = routeOf(chop)
  local br = { base = #route, dir = dir }
  local depth = #chop.path
  chop.branch = br
  rig.saveState()
  local cells, status = followBranch(rig, chop, br, maxCells)
  if status then
    return cells, status
  end
  chop.route = slice(route, br.base)
  chop.branch = nil
  rig.saveState()
  local ok, why = rig:unwind(depth)
  if not ok then
    return cells, poseStatus(why)
  end
  return cells
end

-- Acacia's second branch: the face step, then up to LIMB_PROBES diagProbes outward, each followed by upRun.
local function followLimb(rig, chop, br)
  local route = routeOf(chop)
  if #route == br.base then
    local found, info
    if rig:face(br.dir) then
      found, info = rig.turtle.inspect()
    end
    if not (found and rig:isLog(info)) then
      return
    end
    local status = extend(rig, chop, { op = "forward", f = br.dir })
    if status then
      return status
    end
  end
  while true do
    local _, status = M.upRun(rig)
    if status then
      return status
    end
    if (br.shifts or 0) >= M.LIMB_PROBES then
      break
    end
    local ok
    ok, status = M.diagProbe(rig, probeOrder(br.shiftDir or br.dir), br)
    if status then
      return status
    end
    if not ok then
      return
    end
  end
  -- a log still diagonal past the third one is the documented leftover: look once, take nothing
  if not br.peeked then
    local depth = #chop.path
    local result = sideStep(rig, chop, br.shiftDir or br.dir)
    if result == "in" then
      -- everything visible from the peek cell is counted, not just the one log above: the limb past the third log
      -- runs on (up and in the shift direction), and what is not seen from here is the documented limit (the count
      -- is a lower bound; in game 4 logs of such a limb stayed uncounted when only one was looked at)
      local seen = 0
      local found, info = rig.turtle.inspectUp()
      if found and rig:isLog(info) then
        seen = seen + 1
      end
      found, info = rig.turtle.inspect()
      if found and rig:isLog(info) then
        seen = seen + 1
      end
      chop.limbsLeft = (chop.limbsLeft or 0) + seen
      br.peeked = true
      rig.saveState()
      local ok, why = rig:unwind(depth)
      if not ok then
        return poseStatus(why)
      end
    elseif result == "skip" then
      br.peeked = true
      rig.saveState()
    else
      return result
    end
  end
end

-- The other fork of a trunk that forks at its base (see descend): from the fork cell the facings other than
-- the one the ascent took are probed for a log diagonally above; the first one is followed like the trunk (up to
-- MAX_SHIFTS shifts, upRun in between). Safe to call again after a reboot.
local function followFork(rig, chop, br)
  local route = routeOf(chop)
  if #route == br.base then
    local order = {}
    for _, f in ipairs(probeOrder(chop.trunk[br.base + 1].f)) do
      if f ~= chop.trunk[br.base + 1].f then
        order[#order + 1] = f
      end
    end
    local ok, status = M.diagProbe(rig, order, br)
    if status then
      return status
    end
    if not ok then
      return
    end
  end
  while true do
    local _, status = M.upRun(rig)
    if status then
      return status
    end
    if (br.shifts or 0) >= M.MAX_SHIFTS then
      return
    end
    local ok
    ok, status = M.diagProbe(rig, probeOrder(br.shiftDir), br)
    if status then
      return status
    end
    if not ok then
      return
    end
  end
end

-- Phases ---------------------------------------------------------------------------------------------------

local function ascend(rig, chop, profile)
  local status = navigate(rig, chop, routeOf(chop))
  if status then
    return finish(rig, chop, status)
  end
  if #chop.route == 0 then
    status = extend(rig, chop, { op = "forward", f = 0 }) -- the base log in front of home
    if status then
      return finish(rig, chop, status)
    end
  end
  while true do
    local _, st = M.upRun(rig)
    if st then
      return finish(rig, chop, st)
    end
    if (chop.shifts or 0) >= profile.shifts then
      break
    end
    local ok
    ok, st = M.diagProbe(rig, probeOrder(chop.shiftDir), chop)
    if st then
      return finish(rig, chop, st)
    end
    if not ok then
      break
    end
  end
  chop.mode = "descend"
  chop.top = rig:cell().y
  chop.trunk = slice(chop.route, #chop.route)
  chop.descIdx = #chop.trunk
  rig.saveState()
end

-- Looks at the 4 faces of the current cell (turning is free of moves); starts an excursion into the first face
-- with a species log. Returns true when it did.
local function scanFaces(rig, chop, profile)
  local p = rig.pose:get()
  for i = 0, 3 do
    local f = (p.f + i) % 4
    if rig:face(f) then
      local found, info = rig.turtle.inspect()
      if found and rig:isLog(info) then
        if profile.limb or chop.branches < M.MAX_BRANCHES then
          chop.branches = chop.branches + 1
          chop.branch = { base = #chop.route, dir = f, kind = profile.limb and "limb" or "branch" }
          chop.mode = "branch"
          rig.saveState()
          return true
        end
        chop.limbsLeft = (chop.limbsLeft or 0) + 1 -- out of excursions: counted, not taken
      end
    end
  end
  return false
end

-- The leaf sweep at the current cell, when the reserve rule asks for one and the cap leaves room.
local function sweep(rig, chop)
  if not chop.leaves or rig:cell().y < chop.top - rig.record.leafBand + 1 then
    return
  end
  if inventory.scan(rig.turtle).free == 0 then
    chop.leaves = false -- no room for what the leaves drop: the sweep is optional, going home is not
    return
  end
  if rig:cap() - (chop.moves - (chop.tripMoves or 0)) < 8 + M.SWEEP_ROOM then
    return
  end
  if saplings.cutLeaves(rig, rig.state, "follow") == false then
    return "blocked"
  end
end

local function descend(rig, chop, profile)
  while true do
    local k = chop.descIdx
    if chop.route == nil or #chop.route ~= k then
      chop.route = slice(chop.trunk, k)
      rig.saveState()
    end
    local status = navigate(rig, chop, chop.route)
    if status then
      return finish(rig, chop, status)
    end
    local y = rig:cell().y
    if y >= chop.top - profile.scanLevels + 1 and not (profile.limb and chop.limbDone) then
      if scanFaces(rig, chop, profile) then
        return
      end
    end
    -- A trunk of one or two logs that shifts at once: the first probe may have taken the second branch (it also
    -- hangs diagonally above the base log) and left the real trunk as an unseen fork. Probe the other facings
    -- there once.
    if profile.shifts > 0 and k <= 2 and not chop.forkDone and chop.trunk[k + 1] and chop.trunk[k + 1].op == "forward" then
      chop.branch = { base = k, kind = "fork" }
      chop.mode = "branch"
      rig.saveState()
      return
    end
    status = sweep(rig, chop)
    if status then
      return finish(rig, chop, status)
    end
    if k <= 1 then
      chop.mode = "home"
      rig.saveState()
      return
    end
    chop.descIdx = k - 1
    chop.route = slice(chop.trunk, k - 1)
    rig.saveState()
  end
end

local function excursion(rig, chop)
  local br = chop.branch
  local status = navigate(rig, chop, routeOf(chop))
  if status then
    return finish(rig, chop, status)
  end
  if br.kind == "limb" then
    status = followLimb(rig, chop, br)
  elseif br.kind == "fork" then
    status = followFork(rig, chop, br)
  else
    local _cells
    _cells, status = followBranch(rig, chop, br, M.BRANCH_CELLS)
  end
  if status then
    return finish(rig, chop, status)
  end
  chop.route = slice(chop.trunk, br.base) -- the way back is the descent's first walk
  chop.branch = nil
  chop.mode = "descend"
  if br.kind == "limb" then
    chop.limbDone = true
  elseif br.kind == "fork" then
    chop.forkDone = true
  end
  rig.saveState()
end

function M.run(rig, state)
  if state ~= rig.state then
    error("chop_follow.run: state must be the rig's state", 2)
  end
  local chop = state.chop
  if chop.mode == "done" then
    return "done"
  end
  local profile = PROFILES[rig.record.key] or DEFAULT_PROFILE
  if chop.mode == nil then
    chop.mode = "ascend"
    chop.route = {}
    chop.shifts = 0
    chop.branches = 0
    chop.limbsLeft = 0
    common.startLeaves(rig, chop)
    rig.saveState()
  end
  if not rig:cell() then
    return "unknown_pose"
  end
  while true do
    local status
    if chop.mode == "ascend" then
      status = ascend(rig, chop, profile)
    elseif chop.mode == "descend" then
      status = descend(rig, chop, profile)
    elseif chop.mode == "branch" then
      status = excursion(rig, chop)
    elseif chop.mode == "home" then
      status = common.walkHome(rig)
      if not status then
        -- a species log straight above home (a second branch that hangs over the turtle's cell) cannot be reached
        -- by the path: counted, not taken
        local found, info = rig.turtle.inspectUp()
        if found and rig:isLog(info) and not chop.homeChecked then
          chop.limbsLeft = (chop.limbsLeft or 0) + 1
        end
        chop.homeChecked = true
        chop.mode = "done"
        rig.saveState()
        return "done"
      end
    else
      error("chop_follow.run: unknown mode " .. tostring(chop.mode), 2)
    end
    if status then
      return status
    end
  end
end

return M
