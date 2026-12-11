-- ranch.qualification: the pinned FixtureEvidence the released ranch turtle runs against. Every value below is read from the
-- probe logs of 2026-12-10 (CC:Tweaked 1.120.2, Minecraft 1.21.1, NeoForge, the probe server's "CC Create" pack, no Advanced
-- Peripherals upgrade on the turtle). A path without a log stays closed: its callback or endpoint is missing, or `allows`
-- refuses the setup, so the wizard never offers it and no command is ever sent for it. Log labels (v0, f1, f2, f3, p1, p2, p3,
-- d1, d2, i1, x1, ...) are the probe names; the evidence table with the line that proves each fact is in
-- .superpowers/sdd/2026-12-10-ranch/task-9-evidence.md (git-ignored) and docs/ranch.md ("Qualified / Gated").
--
-- Qualified (all with exactly one work post, or none for eggs):
--   cow    plain milk: one Empty Bucket in its own slot, `turtle.place()` at the work face (p1, f1_cow)
--   sheep  native wool: Shears selected and `turtle.place()`, white wool lands in the pack, 1 to 3 per shear (p2, f1_sheep)
--   chicken passive eggs: a hopper floor chained into the chest below the dock (p3.hopper)
-- Gated, no evidence: breeding pairs (calves land in the aisle, f2; readiness and growth under a real player never run), feeding
-- (chicken geometry and a planted crop, f1_chicken), pig (f2_pig: the pigs left every pen), a right-hand or hopper collector,
-- wool of any other colour, the optional cores (x1: census 11 of 13, no qualified catch area), the water catch channel.
--
-- Interface: get(key) -> FixtureEvidence | nil (a fresh table each call); keys(species) -> the fixture keys of a species.
-- The callbacks follow the header of ranch.nav (Task 2 to 5): each is passive, reads only what the turtle it is handed shows,
-- and answers true or a plain value; anything the logs do not prove answers false.
local M = {}

local AIR = "No block to inspect" -- turtle.inspect() of an empty cell (v0, f3)
local CHEST = "minecraft:chest"
local MILK, BUCKET, WOOL, SHEARS = "minecraft:milk_bucket", "minecraft:bucket", "minecraft:white_wool", "minecraft:shears"
local STONE, DIAMOND = "minecraft:stone", "minecraft:diamond_block"
local MAX_WOOL = 3 -- worst yield of one shear (p2: 1 to 3 in 80 shearings)
local CHEST_SIZE = 27 -- a single chest (d1: size 27)
local LAST_SLOT = 15 -- slot 16 holds the fuel and is never room for cargo (d2)

-- Block ids as the probes read them (v0): overhead markers at the dock and post 1, the aisle's west wall, the block that
-- ends the aisle, and the chest behind the dock.
local MARKERS = { dock = "minecraft:lapis_block", [1] = "minecraft:gold_block" }

-- Per species: the one product, its posts, the one collector the setup may choose, the capacity bound (a bound the logs
-- do not contradict, not a proven maximum: two adults shared one cell in f1 case 22; one hen was observed in p3), and the
-- shear mode. `collector`: wool lands in the pack (p2), its hopper floor catches about one in forty (p2.hopper), so wool
-- has no passive path; eggs reach the delivery chest through the hopper floor chain (p3.hopper).
local SPECIES = {
  cow = { product = "milk", stations = 1, collector = "none", capacity = 2, shear = "off" },
  sheep = { product = "wool", stations = 1, collector = "none", capacity = 2, shear = "native" },
  chicken = { product = "eggs", stations = 0, collector = "delivery", capacity = 1, shear = "off" },
}

local function isInt(v) return type(v) == "number" and v == math.floor(v) end

local function totals(scan)
  local out = {}
  for _, item in pairs(type(scan) == "table" and type(scan.slots) == "table" and scan.slots or {}) do
    if type(item) == "table" and type(item.name) == "string" and isInt(item.count) then
      out[item.name] = (out[item.name] or 0) + item.count
    end
  end
  return out
end

local function otherWool(a, b)
  for name, n in pairs(a) do
    if name ~= WOOL and name:match("^minecraft:[%w_]+_wool$") and n ~= (b[name] or 0) then return true end
  end
  return false
end

local function build(key, spec)
  local fixture = {
    key = key, species = key, revision = 1, faceRevision = 1, capacity = spec.capacity, moveFuel = true,
    source = {
      -- pack: the probe server runs Shaka's "CC Create" pack; its VERSION was not recorded (UNVERIFIED).
      -- ap: Advanced Peripherals 0.8.2a was installed on the probe server; the turtle had no AP upgrade, so no path here uses it.
      minecraft = "1.21.1", pack = "CC Create (pack version UNVERIFIED)", loader = "neoforge 21.1.266", cc = "1.120.2",
      ap = "0.8.2a",
      record = "ranch probe logs 2026-12-10: v0 f1 f3 p1 p2 p3 d1 d2 i1",
    },
    markers = { dock = MARKERS.dock, [1] = spec.stations >= 1 and MARKERS[1] or nil },
    endpoints = { delivery = CHEST },
  }

  -- The setup the logs qualify, and nothing else: one post (none for eggs), the species' own product, no feeding, no pair,
  -- no core, the collector named above.
  function fixture.allows(cfg)
    if type(cfg) ~= "table" then return false, "no setup" end
    if cfg.species ~= key then return false, "wrong species" end
    if cfg.products ~= spec.product then
      return false, "only " .. spec.product .. " is qualified for " .. key .. " (breeding is not)"
    end
    if cfg.stations ~= spec.stations then
      return false, spec.stations == 0 and "eggs need no work post" or "one work post is qualified, a breeding pair is not"
    end
    if cfg.feedInput ~= false then return false, "a feed chest is not qualified" end
    if cfg.coreCensus ~= false or cfg.corePickup ~= false then return false, "the automata cores are not qualified" end
    if cfg.collector ~= spec.collector then
      return false, 'the collector "' .. tostring(spec.collector) .. '" is the only one qualified for ' .. spec.product
    end
    if cfg.shear ~= spec.shear then return false, "wrong shear mode" end
    if cfg.cull ~= "off" then return false, "culling is not qualified" end
    return true
  end

  -- inspect() of an empty cell is exactly {false, "No block to inspect"}; water and every block are not air (f3: forward
  -- succeeded into water). Entities never show, so the turtle may push one: qualified for a cow, baby, item or stand (f3).
  function fixture.isAir(found, detail)
    if found == false then return detail == AIR end
    return found == true and type(detail) == "table" and detail.name == "minecraft:air"
  end

  -- the overhead marker of the pose's post (post = minus z in the dock frame; v0)
  function fixture.observeMarker(pose, turtle)
    if type(pose) ~= "table" or not isInt(pose.z) then return false end
    local post = -pose.z
    if post < 0 or post > spec.stations then return false end
    local found, info = turtle.inspectUp()
    return found == true and type(info) == "table" and info.name == (post == 0 and MARKERS.dock or MARKERS[post])
  end

  -- The block a pose faces that is static and positive: the end of the aisle (north, at the last post only), the west wall
  -- (any post), and, at the dock facing south, the chest behind it (v0). The east face is the work face: whatever stands there
  -- (air, an animal, a block somebody put there) proves nothing, so a pose facing it has NO expected block.
  local function expected(pose)
    if pose.f == 0 and -pose.z == spec.stations then return DIAMOND end
    if pose.f == 3 then return STONE end
    if pose.f == 2 and pose.z == 0 then return CHEST end
  end
  -- A turn is decided only when BOTH candidate facings have a positive static block that differs, and the block read equals
  -- exactly one of them. A candidate facing the work face (or any cell with nothing static) leaves it undecided: a changed
  -- work face could otherwise be read as the other candidate's marker (review of task 9: a diamond on the east face).
  function fixture.recoverMarker(from, to, turtle)
    if type(from) ~= "table" or type(to) ~= "table" then return nil end
    local ef, et = expected(from), expected(to)
    if ef == nil or et == nil or ef == et then return nil end
    local found, info = turtle.inspect()
    if found ~= true or type(info) ~= "table" then return nil end
    if info.name == et then return to end
    if info.name == ef then return from end
  end

  -- The dock's facing, checked before a first setup saves anything (the layout is left and right of the turtle facing the aisle):
  -- ahead is the open aisle cell (a one-post module) or the diamond end block (eggs, no post), and, when `turn` is allowed, a solid
  -- block stands on the turtle's right. A dock facing a pen or a wall fails.
  function fixture.verifyDockFacing(cfg, turtle, turn)
    local found, info = turtle.inspect()
    if spec.stations == 0 then
      if not (found == true and type(info) == "table" and info.name == DIAMOND) then return false end
    elseif not fixture.isAir(found, info) then
      return false
    end
    if not turn then return true end
    if turtle.turnRight() ~= true then return false end
    local rf, ri = turtle.inspect()
    local back = turtle.turnLeft()
    return back == true and rf == true and type(ri) == "table" and not fixture.isAir(rf, ri)
      and ri.name ~= "minecraft:water" and ri.name ~= "minecraft:lava"
  end

  -- the work face is the open cell east of the aisle: nothing in front (a block, bars, a fence and water all refuse; a bucket
  -- scoops water from a wet empty cell, f1_cow 30 and 31)
  function fixture.verifyFace(station, turtle)
    if station ~= 1 or spec.stations < 1 then return false end
    local found, info = turtle.inspect()
    return fixture.isAir(found, info)
  end

  -- Only the delivery chest, seen from the dock at facing 0 (v0, d1: `minecraft:chest`, size 27 single). A double chest reports
  -- 54 slots and is refused; a hopper drains the turtle (d1), a barrel and a dropper were not probed. The feed chest and the
  -- collector have no path here. Spill on a vanished receiver: see docs/ranch.md ("Delivery chest and its catch").
  function fixture.verifyEndpoint(role, pose, turtle, peripheral)
    if role ~= "delivery" or type(pose) ~= "table" or pose.f ~= 0 or type(peripheral) ~= "table" then return false end
    local found, info = turtle.inspectDown()
    if found ~= true or type(info) ~= "table" or info.name ~= CHEST then return false end
    local wrapped = peripheral.wrap("bottom")
    return type(wrapped) == "table" and wrapped.size() == CHEST_SIZE
  end

  function fixture.productJobs(cfg)
    local jobs = {}
    if type(cfg) ~= "table" or fixture.allows(cfg) ~= true then return jobs end
    if spec.product == "eggs" then
      jobs[1] = { kind = "eggs", station = 0 }
    else
      for i = 1, cfg.stations do jobs[i] = { kind = spec.product, station = i } end
    end
    return jobs
  end

  -- the worst cargo: a Milk Bucket (stack 1, i1), up to 3 white wool per shear (p2: 1 to 3 in 80 shearings)
  function fixture.productCargo(jobs)
    local out = {}
    for _, job in ipairs(jobs) do
      if job.kind == "milk" then out[#out + 1] = { name = MILK, count = 1, stackLimit = 1, identityKnown = true }
      elseif job.kind == "wool" then out[#out + 1] = { name = WOOL, count = MAX_WOOL, stackLimit = 64, identityKnown = true } end
    end
    return out
  end

  -- milk replaces exactly one bucket in its own slot (p1 A1..A10); with two in the slot and no free slot the milk is lost
  -- (p1.fullpack). Wool goes to the first free slot or merges into a white stack: it needs an empty slot or room for 3.
  function fixture.productFits(job, scan)
    if type(job) ~= "table" or type(scan) ~= "table" or type(scan.slots) ~= "table" then return false end
    if job.kind == "eggs" then return true end
    if job.kind == "milk" then
      for i = 1, LAST_SLOT do
        local item = scan.slots[i]
        if type(item) == "table" and item.name == BUCKET and item.count == 1 then return true end
      end
      return false
    end
    -- wool: the colour of the sheep is unknown before the shear, so only an EMPTY slot takes the worst yield whatever the colour
    -- (a white stack with room would not take red wool: it would spill, review of task 9)
    for i = 1, LAST_SLOT do
      if scan.slots[i] == nil then return true end
    end
    return false
  end

  function fixture.productDelta(job, slot, before, after)
    local b, a = totals(before), totals(after)
    if job.kind == "eggs" then return { job = job, code = "checked", cargoGained = 0, uncertain = false } end
    if job.kind == "milk" then
      local milk, bucket = (a[MILK] or 0) - (b[MILK] or 0), (a[BUCKET] or 0) - (b[BUCKET] or 0)
      local rest = false
      for name, n in pairs(a) do
        if name ~= MILK and name ~= BUCKET and n ~= (b[name] or 0) then rest = true end
      end
      for name, n in pairs(b) do
        if name ~= MILK and name ~= BUCKET and n ~= (a[name] or 0) then rest = true end
      end
      if not rest and milk == 1 and bucket == -1 then return { job = job, code = "milked", cargoGained = 1, uncertain = false } end
      if not rest and milk == 0 and bucket == 0 then return { job = job, code = "miss", cargoGained = 0, uncertain = false } end
      return { job = job, code = "miss", cargoGained = math.max(0, milk), uncertain = true }
    end
    -- wool: white wool aboard, the shears one wear point worse with a new components hash (i1, p2), or gone on the last point
    local cargo = (a[WOOL] or 0) - (b[WOOL] or 0)
    local was = type(before) == "table" and before.slots and before.slots[slot] or nil
    local now = type(after) == "table" and after.slots and after.slots[slot] or nil
    if type(was) ~= "table" or was.name ~= SHEARS then
      return { job = job, code = "miss", cargoGained = math.max(0, cargo), toolChanged = true, uncertain = true }
    end
    local gone = now == nil or now.name ~= was.name
    local changed, qualified
    if gone then
      changed = true
      qualified = isInt(was.damage) and isInt(was.maxDamage) and was.damage + 1 == was.maxDamage
    else
      changed = now.damage ~= was.damage or now.maxDamage ~= was.maxDamage or now.nbt ~= was.nbt
      qualified = isInt(was.damage) and isInt(now.damage) and isInt(was.maxDamage) and now.maxDamage == was.maxDamage
        and now.damage - was.damage == 1 and now.nbt ~= was.nbt
    end
    local code = gone and "tool_broke" or (changed or cargo > 0) and "sheared" or "miss"
    -- a shear is certain only with the observed wool of the pinned bound (1 to 3, p2) and the qualified wear; a yield of zero
    -- (spilled or lost) or of four or more is uncertain, and so is wool without wear
    local counted = code == "miss" or (cargo >= 1 and cargo <= MAX_WOOL)
    return { job = job, code = code, cargoGained = math.max(0, cargo), toolChanged = changed,
      uncertain = not qualified or not counted or otherWool(a, b) or (cargo > 0 and not changed) }
  end

  return fixture
end

function M.get(key)
  local spec = type(key) == "string" and SPECIES[key] or nil
  if not spec then return nil end
  return build(key, spec)
end

-- The fixture keys a setup of `species` may be built to (keys equal species keys here); none for a species without evidence.
function M.keys(species)
  if type(species) == "string" and SPECIES[species] then return { species } end
  return {}
end

return M
