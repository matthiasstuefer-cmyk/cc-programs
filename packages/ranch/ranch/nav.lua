-- ranch.nav: the guarded walk along the compiled aisle. Every step goes through the journal's pose core, so
-- the pose is saved before the turtle acts and committed (with its post) after. Nothing here digs, searches
-- for another way, opens a gate or retries: a refusal is a Result with the exact post, and the step is
-- held verbatim until the same step is offered again.
--
-- Fixture callbacks (the plan's FixtureEvidence contract; the fixture does its own passive inspecting through
-- the turtle it is handed, and nothing here digs, places or moves a thing to find out):
--   fixture.isAir(found, detail) -> boolean: the first two results of turtle.inspect() of the cell ahead.
--   fixture.observeMarker(pose, turtle) -> boolean: the overhead marker the turtle sees is the one of `pose`
--     (a dock-frame pose; one marker above each post, 0 = dock).
--   fixture.recoverMarker(from, to, turtle) -> Pose | nil: of two candidate poses at one post (they differ only
--     in facing), the one a positive static block in front proves; nil when it proves neither or both.
--   fixture.verifyFace(station, turtle) -> boolean: the fixed work-face geometry at the post.
--   fixture.verifyEndpoint(role, pose, turtle, peripheral) -> boolean: the fixed receiver or source of `role`
--     ("delivery" below the dock, "feed" behind it, "collector" to its right) is what the fixture qualified, seen
--     from `pose` (the settled dock pose: facing 0 for delivery and for the collector, 2 for feed). The collector is
--     the turtle's `right` peripheral side at facing 0: observing it never turns the turtle. Passive (Task 3).
--   fixture.moveFuel: boolean, one fuel per forward is qualified.
--   Product callbacks (Task 5, ranch.products; each answer is read through a protected call and shape-checked):
--   fixture.productJobs(cfg) -> ProductJob[]: the jobs the fixture qualified for this config, { kind = "milk" | "wool" |
--     "eggs", station } (station 0 for eggs only), in the order a pass takes them.
--   fixture.productCargo(jobs) -> Stack[]: the worst cargo those milk and wool jobs bring aboard, one stack list for
--     depot.preflight (Stack: turtle_lib.inventory.fits).
--   fixture.productFits(job, scan) -> boolean: the turtle's own room (a plain Scan) holds the worst yield of one job.
--   fixture.productDelta(job, slot, before, after) -> ProductOutcome: the qualified reading of one job's slot changes
--     (slot = the supply's slot, before and after plain Scans): { job, code = milked | sheared | tool_broke, cargoGained,
--     toolChanged?, uncertain }. It may confirm what the slot deltas show or mark it uncertain; a different answer is a
--     fixture fault.
--   fixture.safeAfterFeed(job) -> boolean (optional): true only where young animals stay out of reach after a feed, so a
--     breeder face on the herd hold may still be worked.
--   Core callbacks (Task 6, ranch.cores; optional, each closes its own feature when missing; every answer is read through a protected
--   call and shape-checked, as are the core's own answers (scanItems, searchAnimals, inspectAnimal, getConfiguration)):
--   fixture.censusPlan(pose) -> CensusPlan | nil (needed by cfg.coreCensus): the qualified census of this module from the settled
--     dock-frame `pose`, nil where it has none. CensusPlan = { covered, species, assign, front? }: covered = true only where the
--     Husbandry core's radius-4 box holds every cell an animal of this module can be in and the containment is independent;
--     species = the registry id that may be inside; assign(animal) -> "A" | "B" | "nursery" | "holding" | "outside" | nil maps one
--     scan entry ({ name, baby, health, x, y, z, id?, uuid? }, x/y/z = the world-axis offsets of the animal from the turtle) to a
--     region of this module's footprint, and answers only what the observation proves (nil near an edge, "outside" only for a cell
--     provably outside); front = true when the ray in front of the turtle at this pose reaches exactly the breeder face's cell.
--   fixture.pickupSlot(station, items, scan) -> integer | nil (needed by cfg.corePickup): `items` = what the Weak core lists on the
--     ground ({ name, count, nbt? }[], one kind of cargo, already bounded by one stack), `scan` = a plain Scan; the one empty
--     non-fuel slot into which these units AND every arrival the qualified catch area allows between two calls insert whole (no
--     partial merge, no shared collection radius with another collector); nil when it cannot certify one.
--   fixture.settlePickup(side) -> boolean (needed by cfg.corePickup): the core on `side` ("left" | "right") has no call still queued
--     (for example because a later main-thread call to the same core returned); false when it cannot say. Without that proof a pending
--     pickup intent stays and every world mutation stays off.
-- A callback that throws or answers anything but true counts as "no", never as evidence.
-- Result = { kind, code?, detail? } (see the plan); detail.station is the exact blocked post.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local stream = require("turtle_lib.state_stream")
local route = require("ranch.route")
local journal = require("ranch.journal")

local copy, isInt, samePose = util.copy, util.isInt, util.samePose

local M = {}

local OPS = { forward = true, turnLeft = true, turnRight = true }

local function result(kind, code, detail)
  return { kind = kind, code = code, detail = detail }
end

local ask = journal.ask

local Nav = {}
Nav.__index = Nav

function M.new(j, route_, fixture, deps)
  if type(j) ~= "table" or type(j.snap) ~= "table" or type(route_) ~= "table" or type(route_.setup) ~= "table"
    or type(fixture) ~= "table" or type(deps) ~= "table" or type(deps.turtle) ~= "table" then
    return nil, "nav: journal, route, fixture and deps.turtle are required"
  end
  local self = setmetatable({ j = j, route = route_, fixture = fixture, deps = deps, stations = route_.setup.stations }, Nav)
  -- The turns this configuration makes, from the legs it compiles: along the aisle (facing 0 out, 2 home, 1 at a
  -- work face) when there are posts, and at the dock only the facings a configured operation needs (2 for a
  -- feed chest behind it, 1 for a collector to its right; 0 is the resting facing). A turn no such leg makes,
  -- such as one toward the left wall or any turn of a dock with nothing to face, is never made.
  local cfg = j.snap.locked
  local function facings(post)
    if post > 0 then return { 0, 1, 2 } end
    local list = { 0 }
    if self.stations > 0 or cfg.feedInput then list[#list + 1] = 2 end
    if cfg.collector == "right" then list[#list + 1] = 1 end
    return list
  end
  self.turns = {}
  for from = 0, self.stations do
    for to = 0, self.stations do
      for _, a in ipairs(facings(from)) do
        for _, b in ipairs(facings(to)) do
          for _, step in ipairs(route.leg(route_, from, a, to, b) or {}) do
            if step.op ~= "forward" then self.turns[step.post .. ":" .. step.op .. ":" .. step.from.f] = true end
          end
        end
      end
    end
  end
  return self
end

-- The settled location: a known pose, no unsettled move or turn, at the dock.
function Nav:atDock()
  local snap = self.j.snap
  return snap.known == true and snap.pending == nil and snap.post == 0
end

-- The step held after a refusal, or nil.
function Nav:held()
  return self.hold and copy(self.hold) or nil
end

local function block(self, step, code, detail)
  self.hold = copy(step)
  return result("blocked", code, detail)
end

local function nameOf(found, detail)
  return found and type(detail) == "table" and type(detail.name) == "string" and detail.name or nil
end

-- Pose must be settled and known before anything is read from the world.
local function settled(self)
  local j = self.j
  if j.fault then return result("error", "save_failed", { why = j.faultWhy }) end
  local snap = j.snap
  if not snap.known then return result("blocked", "unknown_pose") end
  if snap.pending then return result("blocked", "pending_recovery") end
end

local function stepShape(self, step, from)
  if type(step) ~= "table" or not OPS[step.op] or not pose.validPose(step.from) or not pose.validPose(step.to)
    or not isInt(step.post) then
    return "bad_step"
  end
  if not samePose(step.from, from) then return "step_mismatch" end
  if not samePose(step.to, pose.nextPose(from, step.op)) then return "bad_step" end
  local post = journal.postOf(step.to, self.stations)
  if post == nil or post ~= step.post then return "off_route" end
  if step.op == "forward" and journal.postOf(from, self.stations) == nil then return "off_route" end
  if step.op ~= "forward" and not self.turns[step.post .. ":" .. step.op .. ":" .. from.f] then return "bad_turn" end
end

-- Fuel the step must leave: an outbound move reserves itself, the way back from its destination and
-- the margin; a move home needs the way that remains.
local function fuelCheck(self, step, outbound, margin)
  local fuel = self.deps.turtle.getFuelLevel()
  if fuel == "unlimited" then return nil end
  if type(fuel) ~= "number" then return result("error", "bad_fuel") end
  local need
  if outbound then
    need = 1 + route.returnMoves(step.post) + margin
  else
    need = route.returnMoves(journal.postOf(step.from, self.stations))
  end
  if fuel < need then
    return block(self, step, "low_fuel", { station = step.post, amount = need })
  end
end

-- One step of a compiled leg (route.leg). outbound: the step leads away from the dock (its fuel reserve
-- includes the margin); margin: the config's fuelMargin. Returns ok, or a blocked/error Result; a blocked
-- step is held and must be offered again verbatim.
function Nav:step(step, outbound, margin)
  local gate = settled(self)
  if gate then return gate end
  if type(outbound) ~= "boolean" or not isInt(margin) or margin < 0 then
    return result("error", "bad_args", { why = "outbound boolean and margin whole number" })
  end
  local j, turtle = self.j, self.deps.turtle
  -- one unresolved intent at a time: an outstanding action is reconciled before anything moves
  if j.snap.action ~= nil then return result("blocked", "action_pending", { station = j.snap.action.station }) end
  local held = self.hold
  if held and not (type(step) == "table" and samePose(step.from, held.from) and samePose(step.to, held.to)
    and step.op == held.op and step.post == held.post) then
    return result("blocked", "held", { station = held.post })
  end
  local from = copy(j.snap.pose)
  local bad = stepShape(self, step, from)
  if bad then return result("error", bad) end
  -- the direction is the step's own: a forward away from the dock is outbound whatever the caller says
  if step.op == "forward" and outbound ~= (step.post > j.snap.post) then
    return result("error", "direction_mismatch", { station = step.post })
  end
  -- a move whose committed pose the snapshot's phase cannot have is refused before it is written
  local legal, why = j:legal(step.to)
  if not legal then return result("blocked", "phase_mismatch", { station = step.post, why = why }) end

  j:drain()
  if step.op == "forward" then
    local at = j.snap.post
    if ask(self.fixture.observeMarker, copy(from), turtle) ~= true then
      return block(self, step, "marker_changed", { station = at })
    end
    local found, detail = turtle.inspect()
    if ask(self.fixture.isAir, found, detail) ~= true then
      return block(self, step, "cell_not_air", { station = step.post, itemId = nameOf(found, detail), side = "front" })
    end
    local short = fuelCheck(self, step, outbound, margin)
    if short then return short end
  end

  j.refusal = nil
  local ok, reason = j.core:journal(step.op)
  if j.fault then return result("error", "save_failed", { why = j.faultWhy }) end
  if not ok then
    -- the journal refused to write the intent (nothing acted): not a save failure
    if j.refusal then return result("blocked", "intent_refused", { station = step.post, why = j.refusal }) end
    if reason == "unknown_pose" or reason == "pending_recovery" then return result("blocked", reason) end
    return block(self, step, step.op == "forward" and "move_failed" or "turn_failed",
      { station = step.post, why = tostring(reason) })
  end
  self.hold = nil
  if step.op ~= "forward" and type(self.deps.onTurn) == "function" then self.deps.onTurn() end
  return result("ok")
end

-- Drops the held step when the pose is settled and nothing is outstanding. Only the dock's own recovery uses it,
-- to walk home with steps of its own after a turn that failed; the worker offers its held step again as before.
function Nav:releaseHold()
  if settled(self) or self.j.snap.action ~= nil then return false end
  self.hold = nil
  return true
end

-- At the dock: known settled pose in the canonical dock facing (0, or the `facing` an operation at the dock
-- asked for: 2 at the feed chest, 1 at the collector), the dock's overhead marker. Passive.
function Nav:verifyDock(facing)
  if facing == nil then facing = 0 end
  if not pose.validFacing(facing) then return result("error", "bad_args", { why = "facing" }) end
  local gate = settled(self)
  if gate then return gate end
  local snap = self.j.snap
  if snap.post ~= 0 then return result("blocked", "not_at_dock", { station = snap.post }) end
  if snap.pose.f ~= facing then return result("blocked", "wrong_facing", { station = 0 }) end
  self.j:drain()
  if ask(self.fixture.observeMarker, copy(snap.pose), self.deps.turtle) ~= true then
    return result("blocked", "marker_changed", { station = 0 })
  end
  return result("ok")
end

-- At a work post, facing its work face, the post's marker above and the fixture's face geometry in front.
-- Passive; call it immediately before an animal action (an outstanding action does not stop it).
function Nav:verifyFace(station)
  local gate = settled(self)
  if gate then return gate end
  if not isInt(station) or station < 1 or station > self.stations then return result("error", "bad_station") end
  local snap = self.j.snap
  if snap.post ~= station then return result("blocked", "not_at_post", { station = station }) end
  if snap.pose.f ~= self.route.workFacing then return result("blocked", "wrong_facing", { station = station }) end
  self.j:drain()
  local turtle = self.deps.turtle
  if ask(self.fixture.observeMarker, copy(snap.pose), turtle) ~= true then
    return result("blocked", "marker_changed", { station = station })
  end
  if ask(self.fixture.verifyFace, station, turtle) ~= true then
    return result("blocked", "face_mismatch", { station = station, side = "front", itemId = nameOf(turtle.inspect()) })
  end
  return result("ok")
end

return M
