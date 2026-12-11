-- ranch.route: compiles the fixed dry aisle from a validated config and its fixture.
-- Dock-relative frame: the dock is post 0 at { x = 0, y = 0, z = 0 }, facing f = 0 (-z, turtle_lib.util.VEC).
-- Post i is i cells forward along -z; the animal cells are on the right (+x) of the posts, so every
-- work face is right-hand (workFacing = 1) at dock height and the aisle itself is only the cells
-- x = 0, z = 0 .. -stations. Travel is turns plus forward steps both ways, never `back`, never a step
-- off the aisle.
-- Route = { posts, workFacing, fingerprint, revision, setup }: posts[0..stations] = { index, x, y, z }.
-- Step = { op, from, to, post }: post is the post of `to`, so a turn names the post it is made at.
local util = require("turtle_lib.util")
local pose = require("turtle_lib.pose")
local config = require("ranch.config")
local species = require("ranch.species")

local isInt, VEC = util.isInt, util.VEC

local M = {}

-- Bump when the aisle layout or the fingerprint text changes: a saved route with another revision is held.
M.REVISION = 1
M.WORK_FACING = 1
M.MAX_POSTS = 2

local function part(value)
  if value == nil then return "-" end
  return tostring(value)
end

-- The normalized setup the fingerprint is made of: geometry, species, evidence revisions and the
-- endpoints in use. Runtime options (intervals, populations, fuel margin, cores, cull) are left out.
local function setupOf(cfg, fixture)
  local sp = species.get(cfg.species)
  local markers = { dock = fixture.markers.dock }
  for i = 1, cfg.stations do markers[i] = fixture.markers[i] end
  local endpoints = { delivery = fixture.endpoints.delivery }
  if cfg.feedInput then endpoints.feed = fixture.endpoints.feed end
  if cfg.collector == "right" then endpoints.collector = fixture.endpoints.collector end
  return {
    revision = M.REVISION, species = sp.key, animalId = sp.animalId, feedId = sp.feedId,
    fixture = fixture.key, fixtureRevision = fixture.revision, faceRevision = fixture.faceRevision,
    dock = { x = cfg.dock.x, y = cfg.dock.y, z = cfg.dock.z, f = cfg.dock.f },
    stations = cfg.stations, products = cfg.products, shear = cfg.shear,
    feedInput = cfg.feedInput, collector = cfg.collector, markers = markers, endpoints = endpoints,
  }
end

-- Exact text, no hash, so two different layouts never share a fingerprint.
local function fingerprint(setup)
  local dock, markers, endpoints = setup.dock, setup.markers, setup.endpoints
  local marks = { "dock:" .. part(markers.dock) }
  for i = 1, setup.stations do marks[#marks + 1] = i .. ":" .. part(markers[i]) end
  return table.concat({
    "route=" .. setup.revision,
    "species=" .. setup.species .. "/" .. setup.animalId .. "/" .. setup.feedId,
    "fixture=" .. setup.fixture .. "@" .. setup.fixtureRevision .. "/" .. setup.faceRevision,
    "dock=" .. table.concat({ dock.x, dock.y, dock.z, dock.f }, ","),
    "posts=" .. setup.stations,
    "mode=" .. setup.products .. "/" .. setup.shear .. "/" .. tostring(setup.feedInput) .. "/" .. setup.collector,
    "markers=" .. table.concat(marks, ","),
    "endpoints=" .. part(endpoints.delivery) .. "," .. part(endpoints.feed) .. "," .. part(endpoints.collector),
  }, ";")
end

-- Whether the evidence `fixture` is still the one a saved fingerprint was made under, judged without trusting the lock's own
-- free fields that the evidence also fixes: every post count from 0 to the posts the evidence really has (consecutive markers
-- from 1) and the species the evidence is for are tried, and the rest comes from the lock (a normalized config). Nothing is
-- invented: a missing marker or endpoint shows as "-". true when one reading gives `saved`; false, or nil, reason when the
-- evidence is too malformed to say. Used only to tell an evidence change from a damaged lock.
function M.evidenceUnchanged(cfg, fixture, saved)
  if type(cfg) ~= "table" or type(fixture) ~= "table" or type(fixture.markers) ~= "table" or type(fixture.endpoints) ~= "table" then
    return nil, "evidence: not a table"
  end
  local sp = species.get(fixture.species)
  if not sp then return nil, "species" end
  local have = 0
  while fixture.markers[have + 1] ~= nil do have = have + 1 end
  local endpoints = { delivery = fixture.endpoints.delivery }
  if cfg.feedInput then endpoints.feed = fixture.endpoints.feed end
  if cfg.collector == "right" then endpoints.collector = fixture.endpoints.collector end
  for stations = 0, have do
    local markers = { dock = fixture.markers.dock }
    for i = 1, stations do markers[i] = fixture.markers[i] end
    local text = fingerprint({
      revision = M.REVISION, species = sp.key, animalId = sp.animalId, feedId = sp.feedId,
      fixture = part(fixture.key), fixtureRevision = part(fixture.revision), faceRevision = part(fixture.faceRevision),
      dock = { x = cfg.dock.x, y = cfg.dock.y, z = cfg.dock.z, f = cfg.dock.f },
      stations = stations, products = cfg.products, shear = cfg.shear,
      feedInput = cfg.feedInput, collector = cfg.collector, markers = markers, endpoints = endpoints,
    })
    if text == saved then return true end
  end
  return false
end

-- Route for a config that validates against `fixture`, or nil, reason.
function M.compile(cfg, fixture)
  if type(fixture) ~= "table" then return nil, "fixture: required" end
  local valid, why = config.validate(cfg, function(key)
    if key == fixture.key then return fixture end
  end)
  if not valid then return nil, why end
  local posts = {}
  for i = 0, valid.stations do posts[i] = { index = i, x = 0, y = 0, z = -i } end
  local setup = setupOf(valid, fixture)
  return { posts = posts, workFacing = M.WORK_FACING, fingerprint = fingerprint(setup), revision = M.REVISION, setup = setup }
end

local function postCount(route)
  if type(route) ~= "table" or type(route.posts) ~= "table" or type(route.posts[0]) ~= "table" then return nil end
  local n = 0
  while route.posts[n + 1] do n = n + 1 end
  return n
end

local function turns(from, wanted, out, at)
  local diff = (wanted - from) % 4
  local op = diff == 3 and "turnLeft" or "turnRight"
  for _ = 1, diff == 3 and 1 or diff do
    local to = pose.nextPose(at, op)
    out[#out + 1] = { op = op, from = at, to = to, post = 0 - to.z }
    at = to
  end
  return at
end

-- Steps from fromPost, facing fromFacing, to toPost, ending facing toFacing (nil: as it arrives).
-- Outward travel faces 0 (-z), the way home faces 2; each cell is one forward after the turns.
-- nil, reason for bad input.
function M.leg(route, fromPost, fromFacing, toPost, toFacing)
  local n = postCount(route)
  if not n then return nil, "route: not a route" end
  if not isInt(fromPost) or not isInt(toPost) or fromPost < 0 or toPost < 0 or fromPost > n or toPost > n then
    return nil, "leg: post out of range"
  end
  if not pose.validFacing(fromFacing) or (toFacing ~= nil and not pose.validFacing(toFacing)) then
    return nil, "leg: facing must be 0 to 3"
  end
  local steps = {}
  local origin = route.posts[fromPost]
  local at = { x = origin.x, y = origin.y, z = origin.z, f = fromFacing }
  if toPost ~= fromPost then
    local travel = toPost > fromPost and 0 or 2
    at = turns(at.f, travel, steps, at)
    for post = fromPost + (travel == 0 and 1 or -1), toPost, (travel == 0 and 1 or -1) do
      local to = pose.nextPose(at, "forward")
      local cell = route.posts[post]
      if to.x ~= cell.x or to.y ~= cell.y or to.z ~= cell.z then return nil, "leg: route does not match its posts" end
      steps[#steps + 1] = { op = "forward", from = at, to = to, post = post }
      at = to
    end
  end
  if toFacing ~= nil then turns(at.f, toFacing, steps, at) end
  return steps
end

-- Moves (fuel) to get home from `post`: one forward per post. Turns cost no fuel.
function M.returnMoves(post)
  if not isInt(post) or post < 0 or post > M.MAX_POSTS then return nil, "returnMoves: post must be 0 to " .. M.MAX_POSTS end
  return post
end

-- Fuel needed to leave the dock for the farthest post and come back, plus the margin.
function M.fuelFloor(farthestPost, margin)
  local moves, why = M.returnMoves(farthestPost)
  if not moves then return nil, "fuelFloor: " .. why end
  if not isInt(margin) or margin < 0 then return nil, "fuelFloor: margin must be a whole number, 0 or more" end
  return 2 * moves + margin
end

-- A world pose (F3 coordinates, f 0..3 north/east/south/west) in the dock frame, for recovery: the
-- dock frame's forward is the dock's facing and its right is the next facing clockwise.
function M.fromWorld(dock, worldPose)
  if not pose.validPose(dock) then return nil, "fromWorld: the dock is not a pose" end
  if not pose.validPose(worldPose) then return nil, "fromWorld: the world pose is not a pose" end
  local dx, dz = worldPose.x - dock.x, worldPose.z - dock.z
  local forward, right = VEC[dock.f], VEC[(dock.f + 1) % 4]
  return {
    x = dx * right.x + dz * right.z,
    y = worldPose.y - dock.y,
    z = -(dx * forward.x + dz * forward.z),
    f = (worldPose.f - dock.f) % 4,
  }
end

return M
