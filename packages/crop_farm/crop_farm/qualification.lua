-- crop_farm.qualification: the live evidence record, the one place that says what the real game has been
-- probed to do. Each item is pinned from a clean probe run (log name and date beside it) or stays CLOSED: a closed
-- item makes the farm hold with its plain "not qualified" screens and touch nothing (no move, cut, descent, transfer
-- or optional core call).
--
--   air(found, detail) -> boolean   the clear-air reading
--   airQualified: boolean           true only once the air reading is pinned; main injects air only then
--   movementFuel: boolean           a move's fuel use is known, so an interrupted move may settle by fuel
--   markerUnique: boolean           the dock marker cannot be mistaken, so an ambiguous turn may settle by it
--   profile(key) -> Evidence | nil  the pinned crop evidence (see profiles.get), nil while unprobed
--   dock: DockQualification         { delivery, collector, seedInput, seedIsolation, seedSourceFixed: boolean,
--                                     fuel = { [itemId] = true } }, the approved dock behaviours
--   crop: { columnClearance: boolean }   the qualified clear-column geometry of the column crops
--   weak: WeakQualification         { aim?, pickupFits?, arrivalBound?, settle? } (see crop_farm.cores); each
--                                   part only where established for the deployment, so {} approves nothing
--   depsOf(q) -> deps               the main.run deps the farm reads from a record shaped like this module
--   gaps(q) -> { string }           what a record still lacks, for the doc and the tests
--
-- Versions of every probe fact below: CC:Tweaked 1.120.2, Minecraft 1.21.1, Advanced Peripherals 0.8.2a, probe day
-- 2026-12-11. Round 1 logs are the 1a_ to 3d_ files, round 2 logs (logs2, named below) are air, air_repeat, move_*, marker,
-- iso_*, placement, fruit_*, deliv_*, maxcount, col_*, pickup and seed; round 3 logs (logs3) are air_cane, marker, move_inner,
-- move_border, iso_<crop>, fruit_<crop>, seed_<item>[.crowded], placement and col_sugar_cane / col_cactus, each with its
-- _repeat server log. docs/crop-farm.md has the evidence table and the list of what is still gated; the evidence review (evidence-findings-1.md) set the standard: a log pins an item only
-- where it shows the target in place right before the action, no error, and for a "works" claim the settled states.
-- Test fixtures with synthetic data live in tests/crop/qualification_fixture.lua and are never loaded by the program.
local profiles = require("crop_farm.profiles")
local util = require("turtle_lib.util")
local config = require("crop_farm.config")

local M = {}

-- PINNED: air. The tuple found=false, detail="No block to inspect" is plain air: 1a_air.log (all three directions, before
-- and after a move), air.log and air_cane.log (air_control, then the move succeeded for one fuel). Everything else reads
-- found=true with the block's name: air.log showed short grass, tall grass (lower half), fern and flowing water (level 8)
-- in the cell by their own inspect, the server readback (air_repeat.log) agreeing, and air_cane.log showed a sugar cane
-- segment (one, then a two-segment column) by inspect (name sugar_cane, age 0), confirmed in place by turtle.compare
-- against a cane item (true) and by every poll of air_cane_repeat.log (96 passes, none failed, stone under the sand), with
-- the move into it refused ("Movement obstructed", fuel unchanged). An armor stand and a loose item stood in the cell
-- (air_repeat.log Pos) and inspect read the tuple, and the move entered; no other entity kind was tried.
M.airQualified = true
function M.air(found, detail)
  return found == false and detail == "No block to inspect"
end

-- PINNED: movementFuel. 1a_air and 2e_fuel: one fuel per successful move, none per refusal. move_inner.log and
-- move_border.log (round 3; the border run starts at 0,-55,0 and crosses z=0 to z=-1) queued four forwards each, the
-- reboot swept 0 to 200 ms in 5 ms steps (41 trials each, 82 in all): every trial printed fuel_equals_moves true. The
-- 25 OLD trials (14 inner, 11 border) ended at the old pose with the fuel unchanged and the call never issued; the 57
-- FULL trials moved four cells for four fuel. No trial ended between (no PARTIAL line in either log, so four queued
-- forwards never split in this sample; the COUNT lines omit a kind that did not occur, the raw OUTCOME lines were
-- counted). The evidence is 82 of 82 trials where pose and fuel agreed. No submitted move that failed to move (old
-- pose, fuel unchanged, call issued) was observed: the retry after such an outcome covers it. The farm journals and
-- settles one move at a time (fuel equal to the saved fuel: not moved; one less: moved).
M.movementFuel = true
-- PINNED: markerUnique. marker.log (round 3, 52 trials of which 26 issued a turn, 6 or 7 OLD and 6 or 7 NEW per turn kind: turnLeft north to west,
-- turnRight west to north, turnRight south to west, turnLeft west to south): the farm's single inspect straight ahead
-- (taken first) read lapis exactly when the real facing was west, in 52 of 52 trials, the real facing taken from the
-- OPPOSITE wall (north gold, south chest, east iron, west lapis), never from the marker. The OLD trials include the two
-- kinds whose old facing is the marker itself (the read stayed lapis), the NEW trials the two whose new facing is the
-- marker (26 of the 52 trials issued a turn before the reboot). The server turtle facing in marker_repeat.log agrees with the four facings seen (one transient poll saw two,
-- mid-turn, and is not aligned to a trial). A block id alone cannot make a twin impossible: the operator keeps the marker
-- block id unique around the dock (docs/crop-farm.md).
M.markerUnique = true

-- The crop data the probes and the game data support. Drops: the worst case per cut from the vanilla 1.21.1 loot tables in
-- the game jar, NOT probe-printed (the sweeps and runs only observed maxima: melon 7 with the pickaxe in fruit_melon.log
-- and iso_melon_*.log, 6 in round 1). Stack limits 64: probe-printed by maxcount.log for every drop and planting item
-- (potato, poisonous potato, beetroot, beetroot seeds, melon slice, pumpkin, carrot, wheat, wheat seeds, coal, charcoal).
-- Tool: bare cannot dig (1b_age_none, 1c_drops_none, 1e_fruit_*_none); the diamond pickaxe cut every crop (1b, 1c, 1e,
-- iso_*, fruit_*).
-- nativeIsolation (every crop), iso_<crop>.log (round 3), slot 16 empty and slot 3 holding the main drop x10, four cuts
-- at the selected slots 8, 8, 1 and 15, each with the target in place read before the cut: the drops go from the selected
-- slot forward, each slot taking the item when it is empty or holds the same item with room. An empty selected slot
-- takes the drop even with a compatible stack in slot 3 (cuts 1 and 3), a compatible selected slot merges (cut 2), an
-- incompatible one passes the second drop on to the next slot (wheat, beetroot), and selected 15 with a second drop sent
-- the seeds into the EMPTY slot 16 (wheat cut 4, beetroot cut 4). The farm's drop-slot model follows that order and also
-- keeps the older compatible-first reading clear of slot 16 (visit.lua). iso_<crop>_slot16_coal.log (round 2): with coal
-- in slot 16 and a full pack the drops stayed in the world.
-- Fruit (melon, pumpkin), fruit_<crop>.log with fruit_<crop>_repeat.log (round 3): at all six stations the server read
-- dirt under the fruit, farmland under the attached stem and the fruit and stem in place in every poll between the
-- arrival stamp and the cut stamp (3 or 4 polls per station, none failed): those server polls are the pre-cut soil reads.
-- The turtle read the fruit and the attached stem before the cut (row 1 on the right, row 2, facing south, on the left,
-- stem facing west); it read the substrate under the fruit cell only after cutting (dirt), and after the cut the cell
-- was empty and the stem an age-7 stem: soilIds dirt and farmland, geometry
-- stem beside fruit.
-- Age crops, placement.log with placement_repeat.log (round 3): the server read hydrated farmland (moisture 7; dry
-- farmland is pending: the earlier nominal dry control read dirt) under the empty cell, then
-- placeDown planted the crop at age 0 (wheat, carrots, potatoes, beetroot; stock 8 to 7); over dirt the same call
-- answered false "Cannot place block here", stock unchanged, cell empty. The farm plants from cruise level and never
-- enters an age or fruit cell: the trample case showed that stepping into the cell turns the farmland to dirt.
local TOOL = "minecraft:diamond_pickaxe"
local VERSIONS = { cct = "1.120.2", ap = "0.8.2a" }

local function age(key, drops, seedStack)
  return { id = "probe-2026-12-11-" .. key, versions = VERSIONS, tool = TOOL, drops = drops, seedStack = seedStack,
    nativeIsolation = true, placement = true }
end

local function fruit(key, drops)
  return { id = "probe-2026-12-11-" .. key, versions = VERSIONS, tool = TOOL, drops = drops,
    soilIds = { "minecraft:dirt", "minecraft:farmland" }, nativeIsolation = true, geometry = true }
end

-- Column crops (round 4, logs4): stack limit 64 printed for both items (maxcount.log of round 4: single and stack of 64);
-- one item per segment cut (six cuts in each insert_<crop>.log; with the soil runs 12 cane and 10 cactus cuts), nativeIsolation as for the other crops (selected 8 and
-- 1 empty took the drop although slot 3 held the same item, slot 16 empty and untouched; selected 15 holding a full
-- cobblestone stack sent the drop to slot 16, the hazard the drop-slot choice avoids); soilIds: the soils the columns stood on
-- in soil_<crop>.log, each read by the server in every poll between the arrival stamp and the cut stamp (2 polls per station,
-- all passing; the crop then cut from cruise and, after the descent, the second segment): cane on sand, red_sand and dirt
-- (water beside), cactus on sand and red_sand. The columns were set by command, so these are soils a column stood on and was
-- cut from, not proof that the game grows the crop there (no random ticks on the probe server). The tool is the diamond
-- pickaxe of the probe turtle (the same runner as the six crops; no bare-hand control for cane and cactus was run).
local function column(key, drops, soilIds)
  return { id = "probe-2026-12-11-" .. key, versions = VERSIONS, tool = TOOL, drops = drops, soilIds = soilIds,
    nativeIsolation = true, geometry = true }
end

local EVIDENCE = {
  wheat = age("wheat", { { id = "minecraft:wheat", count = 1, stackLimit = 64 },
    { id = "minecraft:wheat_seeds", count = 4, stackLimit = 64 } }, 64),
  carrots = age("carrots", { { id = "minecraft:carrot", count = 5, stackLimit = 64 } }, 64),
  -- potatoes: nativeIsolation from potato_iso.log (final wave, probe 09, slot 16 empty, potato x10 in slot 3, every cut
  -- read the age-7 target first, digDown true): iso_potatoes.log had only ordinary potatoes, potato_iso.log the co-drop:
  -- selected 8 (empty), attempt 181: potato x2 into 8, poisonous potato x1 into 9 (log lines 183 to 185); selected 15
  -- (empty), attempt 108: potato x3 into 15, poisonous potato x1 into SLOT 16 (lines 293 to 295), which the farm's
  -- drop-slot choice (visit.lua) never allows; the earlier cuts of both cases put potatoes into the selected slot.
  potatoes = age("potatoes", { { id = "minecraft:potato", count = 5, stackLimit = 64 },
    { id = "minecraft:poisonous_potato", count = 1, stackLimit = 64 } }, 64),
  beetroot = age("beetroot", { { id = "minecraft:beetroot", count = 1, stackLimit = 64 },
    { id = "minecraft:beetroot_seeds", count = 4, stackLimit = 64 } }, 64),
  melon = fruit("melon", { { id = "minecraft:melon_slice", count = 7, stackLimit = 64 } }),
  pumpkin = fruit("pumpkin", { { id = "minecraft:pumpkin", count = 1, stackLimit = 64 } }),
  sugar_cane = column("sugar_cane", { { id = "minecraft:sugar_cane", count = 1, stackLimit = 64 } },
    { "minecraft:sand", "minecraft:red_sand", "minecraft:dirt" }),
  cactus = column("cactus", { { id = "minecraft:cactus", count = 1, stackLimit = 64 } },
    { "minecraft:sand", "minecraft:red_sand" }),
}

function M.profile(key)
  local record = EVIDENCE[key]
  if record == nil then return nil end
  return util.copy(record)
end

-- PINNED: collector (2b_dock_delivery_*: the rear chest surveys correctly empty, stocked, full and absent), seedSourceFixed
-- (the same rear chest read from both orientations, 2b_dock_delivery_partial_compat), fuel coal (2e_fuel: refuel(1) from
-- slot 16 gave 80 with three coal left; the coal identity is inferred from the 80 fuel and the three left, 2e_fuel logged no slot-16 read before the call; charcoal was not run, maxcount.log only printed its stack limit), delivery (2b plus
-- deliv_wheat_room4.log and deliv_two_stacks.log: a request larger than the room moved exactly the room, 4 of 64 and
-- 2+3 over two stacks, the survey delta equal to what left the turtle, then "No space for items" with 0 moved, and
-- deliv_absent.log: with no chest below, dropDown answers true and the four stacks lie loose beside the dock, read back
-- by entity).
-- PINNED: seedInput and seedIsolation, seed_<item>.log and seed_<item>.crowded.log (round 3; wheat_seeds, carrot, potato,
-- beetroot_seeds, each from a pure chest of 64, 64 and 20 with slot 16 empty): bounded draws of 8 into an empty slot, 14
-- into a slot with exactly 14 of room, 64 into an empty slot (taken across two source stacks) and 30 into an empty
-- slot (the chest lost exactly what was asked in every call), and with slots 1 to 14 full of cobblestone and slot 15
-- holding 40, a draw of 24 (exactly the room) filled slot 15 and slot 16 stayed empty. A draw larger than the room spilled
-- into slot 16 (the second crowded ask: 24 into a full slot 15 landed in slot 16), which the depot never asks: it asks for
-- min(need, room of the chosen slot, source, SUCK_MAX); a request of 100 THREW "Item count 100 out of range", so the depot
-- asks for one stack at most (config.SUCK_MAX).
M.dock = {
  delivery = true, collector = true, seedInput = true, seedIsolation = true, seedSourceFixed = true,
  fuel = { ["minecraft:coal"] = true },
}

-- PINNED: columnClearance. col_sugar_cane.log and col_cactus.log (round 3, stone under the sand so the column stands):
-- at the stations with the three segments in place (five for sugar cane, four for cactus), the segment was read before
-- each cut, the third cut from cruise (one item per successful segment cut, taken with slot 16 selected; the cell then
-- read empty), the descent into the emptied cell moved for one fuel, the second segment was read and cut, the base
-- segment stayed (read once from below), and the turtle climbed back. At the race station (K4 in both logs) the
-- segment was PLACED back into the emptied cell by the repeat command (not grown) before the descent, and down()
-- answered false "Movement obstructed"; the log prints the fuel only after that refusal. A segment standing in the next
-- cruise cell was read ahead (sugar cane K6). The cactus K6 column was absent and gave only the empty-cell descent.
-- Stack limits, native insertion and soils of the column crops: round 4 (column() above).
M.crop = { columnClearance = true }

-- The optional Weak core stays unpinned (3c_aim.log, 3d_pickup*.log: docs/crop-farm.md says what they showed).
M.weak = {}

-- The profile of key bound to the record's evidence. Without evidence the unbound profile (the visit then holds
-- with profile_unqualified); evidence the profile refuses also leaves it unbound; an unknown key is nil, reason.
local function profileOf(q, key)
  local evidence = q.profile(key)
  if evidence ~= nil then
    local bound = profiles.get(key, evidence)
    if bound then return bound end
  end
  return profiles.get(key)
end

-- What main.run reads from a record. Absent or false evidence stays absent or false: isAir is given only when
-- the record says the air reading is pinned.
function M.depsOf(q)
  local deps = {
    movementFuel = q.movementFuel == true,
    markerUnique = q.markerUnique == true,
    dockQualification = q.dock,
    cropQualification = q.crop,
    weakQualification = q.weak,
    profileFor = function(key) return profileOf(q, key) end,
  }
  if q.airQualified == true and type(q.air) == "function" then deps.isAir = q.air end
  return deps
end

function M.deps() return M.depsOf(M) end

-- True when the dock approves at least one fuel id the depot can actually burn (an id in config.FUEL_IDS, approved true).
function M.fuelReady(dock)
  if type(dock) ~= "table" or type(dock.fuel) ~= "table" then return false end
  for id in pairs(config.FUEL_IDS) do
    if dock.fuel[id] == true then return true end
  end
  return false
end

local DOCK_KEYS = { "delivery", "collector", "seedInput", "seedIsolation", "seedSourceFixed" }

-- The list of required evidence a record lacks (names as the doc's gated list uses them). The optional Weak
-- parts are not required: the farm works without them.
function M.gaps(q)
  local out = {}
  if q.airQualified ~= true or type(q.air) ~= "function" then out[#out + 1] = "air" end
  if q.movementFuel ~= true then out[#out + 1] = "movementFuel" end
  if q.markerUnique ~= true then out[#out + 1] = "markerUnique" end
  for _, k in ipairs(DOCK_KEYS) do
    if type(q.dock) ~= "table" or q.dock[k] ~= true then out[#out + 1] = "dock." .. k end
  end
  if not M.fuelReady(q.dock) then out[#out + 1] = "dock.fuel" end
  if type(q.crop) ~= "table" or q.crop.columnClearance ~= true then out[#out + 1] = "crop.columnClearance" end
  for _, key in ipairs(profiles.keys()) do
    local evidence = q.profile(key)
    if evidence == nil or not profiles.get(key, evidence) then out[#out + 1] = "profile." .. key end
  end
  return out
end

return M
