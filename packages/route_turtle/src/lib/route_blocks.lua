-- Route turtle building blocks beyond moving and transferring items: craft, select,
-- transfer, keepFree, dumpExcept and use. Like route_steps, each executor runs where the
-- turtle stands and returns true, or false, { reason, ... }; resume says the step may have
-- been interrupted by a reboot, so it re-checks what already happened. Steps that change
-- the inventory or the world set r.worked, so an idle loop round is told from a busy one.
local route_steps = require("src.lib.route_steps")
local route_joblog = require("src.lib.route_joblog")
local route_util = require("src.lib.route_util")

local M = {}

local SLOTS = route_util.SLOTS
local GRID_SLOTS = route_util.GRID_SLOTS
local IS_GRID = route_util.IS_GRID
local DIRS = route_util.DIRS
local AIR = "minecraft:air"
local fail, save = route_steps.fail, route_steps.save
local findSlot, detail = route_steps.findSlot, route_steps.detail

-- craft ----------------------------------------------------------------------------------

-- Moves the whole stack in slot out of the crafting grid into the other slots (stacking
-- onto the same item first). False when they have no room.
local function moveAway(t, slot)
  local d = t.getItemDetail(slot)
  for pass = 1, 2 do
    for dest = 1, SLOTS do
      if t.getItemCount(slot) == 0 then
        return true
      end
      local there = t.getItemDetail(dest)
      local fits = not IS_GRID[dest] and (pass == 1 and there and there.name == d.name or pass == 2 and not there)
      if fits then
        t.select(slot)
        t.transferTo(dest)
      end
    end
  end
  return t.getItemCount(slot) == 0
end

-- Puts n of each recipe item into its grid slot and empties the other grid slots. Slots
-- outside the grid are left alone: craft only reads the 3x3 grid.
local function arrange(t, grid, n)
  for _, g in ipairs(GRID_SLOTS) do
    local d = t.getItemDetail(g)
    if d and d.name ~= grid[g] and not moveAway(t, g) then
      return fail("inventory_full", { slot = g })
    end
  end
  for _, g in ipairs(GRID_SLOTS) do
    local item = grid[g]
    local need = item and n - t.getItemCount(g) or 0
    for src = 1, SLOTS do
      if need <= 0 then
        break
      end
      local d = src ~= g and t.getItemDetail(src)
      if d and d.name == item then
        -- Another recipe slot of the same item keeps the n it needs itself.
        local spare = grid[src] == item and d.count - n or d.count
        local amount = math.min(spare, need, t.getItemSpace(g))
        if amount > 0 then
          local had = t.getItemCount(g)
          t.select(src)
          t.transferTo(g, amount)
          need = need - (t.getItemCount(g) - had)
        end
      end
    end
    if need > 0 then
      return fail("missing_item", { item = item, need = n })
    end
  end
  return true
end

-- Crafts already done by an interrupted step: what the recipe items fell by, per craft.
-- Uses the item that fell the most, in case the product is itself an ingredient.
local function craftsDone(grid, before, now)
  local per = {}
  for _, item in pairs(grid) do
    per[item] = (per[item] or 0) + 1
  end
  local done = 0
  for item, slots in pairs(per) do
    done = math.max(done, math.floor(((before[item] or 0) - (now[item] or 0)) / slots))
  end
  return done
end

function M.craft(r, s, resume)
  local t = r.ctx.turtle
  if type(t.craft) ~= "function" then
    return fail("not_crafting_turtle")
  end
  local remaining = s.count
  if resume and r.st.before then
    remaining = s.count - craftsDone(s.grid, r.st.before.items or {}, route_steps.countByName(t))
    if remaining <= 0 then
      return true
    end
  else
    r.st.before = { count = route_steps.countMatching(t), items = route_steps.countByName(t) }
    local saved, sf = save(r)
    if not saved then
      return saved, sf
    end
  end
  local ok, f = arrange(t, s.grid, remaining)
  if not ok then
    return ok, f
  end
  -- Never craft() bare, and never craft(n) before craft(0) said the recipe is valid.
  local valid, why = t.craft(0)
  if not valid then
    return fail("no_recipe", { detail = why })
  end
  -- The output goes to the selected slot first: an empty slot outside the grid.
  local out
  for slot = 1, SLOTS do
    out = out or (not IS_GRID[slot] and t.getItemCount(slot) == 0 and slot) or nil
  end
  if not out then
    return fail("inventory_full", { detail = "no free slot outside the crafting grid" })
  end
  t.select(out)
  local crafted, cwhy = t.craft(remaining)
  if not crafted then
    return fail("craft_failed", { detail = cwhy })
  end
  return true
end

-- select / transfer ----------------------------------------------------------------------

function M.select(r, s)
  local t = r.ctx.turtle
  local slot = s.slot or findSlot(t, s.item)
  if not slot then
    return fail("missing_item", { item = s.item })
  end
  t.select(slot)
  return true
end

-- Slots to take from, in order: the one slot, or every other slot holding the item.
local function sources(t, from, to)
  if type(from) ~= "table" then
    return { from }
  end
  local out = {}
  for slot = 1, SLOTS do
    if slot ~= to and route_steps.slotMatch(t, slot, from.item) > 0 then
      out[#out + 1] = slot
    end
  end
  return out
end

-- Moves count items (or all) into slot `to`. before.count is the target slot's count when
-- the step started, so a resumed step moves only what is left.
function M.transfer(r, s, resume)
  local t, to = r.ctx.turtle, s.to
  if not (resume and r.st.before) then
    r.st.before = { count = t.getItemCount(to) }
    local saved, sf = save(r)
    if not saved then
      return saved, sf
    end
  end
  local all = s.count == "all"
  local moved = t.getItemCount(to) - r.st.before.count
  local left = all and math.huge or s.count - moved
  local any = moved > 0
  for _, src in ipairs(sources(t, s.from, to)) do
    if left <= 0 then
      break
    end
    local have = t.getItemDetail(src)
    local there = t.getItemDetail(to)
    if have then
      if there and there.name ~= have.name then
        return fail("target_slot_busy", { slot = to, item = there.name })
      end
      local amount = math.min(have.count, left, t.getItemSpace(to))
      if amount > 0 then
        local was = t.getItemCount(to)
        t.select(src)
        t.transferTo(to, amount)
        local got = t.getItemCount(to) - was
        left, any = left - got, any or got > 0
        if got > 0 then
          r.worked = true
        end
      end
    end
  end
  if not all and left > 0 then
    if t.getItemSpace(to) == 0 then
      return fail("target_slot_full", { slot = to })
    end
    return fail("not_enough_items", { missing = left })
  end
  if not any then
    return fail("missing_item", { slot = type(s.from) == "number" and s.from or nil, item = type(s.from) == "table" and s.from.item or nil })
  end
  return true
end

-- keepFree / dumpExcept ------------------------------------------------------------------

-- Drops the whole stack in slot toward d: true, or false, { reason = "target_full" }.
local function dropStack(r, slot, d)
  local t = r.ctx.turtle
  t.select(slot)
  t[d.drop]()
  if t.getItemCount(slot) > 0 then
    return fail("target_full", { slot = slot })
  end
  r.worked = true
  return true
end

-- Slots holding fuel ({ [slot] = true }), found with refuel(0), which only checks.
local function fuelSlots(t)
  local out = {}
  for slot = 1, SLOTS do
    if t.getItemCount(slot) > 0 then
      t.select(slot)
      out[slot] = t.refuel(0) == true
    end
  end
  return out
end

-- Runs drops(), then logs what left the turtle toward s.dir (the transfer log has every
-- take and drop that moves items).
local function logged(r, s, drops)
  local before = route_steps.countByName(r.ctx.turtle)
  local ok, f = drops()
  route_joblog.moved(r, "drop", before, route_steps.countByName(r.ctx.turtle), s.dir)
  return ok, f
end

local freeSlots

-- Drops stacks toward s.dir until s.slots slots are empty: the smallest stacks first,
-- never fuel. Re-running it after a reboot finds the end state already reached.
function M.keepFree(r, s)
  return logged(r, s, function()
    return freeSlots(r, s)
  end)
end

function freeSlots(r, s)
  local t, d = r.ctx.turtle, DIRS[s.dir]
  local fuel = fuelSlots(t)
  local function free()
    local n = 0
    for slot = 1, SLOTS do
      if t.getItemCount(slot) == 0 then
        n = n + 1
      end
    end
    return n
  end
  while free() < s.slots do
    local pick
    for slot = 1, SLOTS do
      local n = t.getItemCount(slot)
      if n > 0 and not fuel[slot] and (not pick or n <= t.getItemCount(pick)) then
        pick = slot
      end
    end
    if not pick then
      return fail("cannot_free_slots", { free = free(), want = s.slots })
    end
    local ok, f = dropStack(r, pick, d)
    if not ok then
      return ok, f
    end
  end
  return true
end

M.fuelSlots = fuelSlots

-- Slots dumpExcept drops: every stack not matching an entry of items, and not fuel
-- unless dropFuel is true. Also used by deposit trips (route_supply).
function M.dumpSlots(t, items, dropFuel)
  local fuel = dropFuel == true and {} or fuelSlots(t)
  local tags = false
  for _, item in ipairs(items) do
    tags = tags or item:sub(1, 1) == "#"
  end
  local out = {}
  for slot = 1, SLOTS do
    local info = t.getItemCount(slot) > 0 and (tags and t.getItemDetail(slot, true) or t.getItemDetail(slot))
    if info then
      local keep = fuel[slot] == true
      for _, item in ipairs(items) do
        keep = keep or route_util.itemMatches(info, item)
      end
      out[#out + 1] = not keep and slot or nil
    end
  end
  return out
end

-- Drops every stack toward s.dir except those matching an entry of s.items. Fuel stays
-- too, unless s.dropFuel is true.
function M.dumpExcept(r, s)
  local d = DIRS[s.dir]
  return logged(r, s, function()
    for _, slot in ipairs(M.dumpSlots(r.ctx.turtle, s.items, s.dropFuel)) do
      local ok, f = dropStack(r, slot, d)
      if not ok then
        return ok, f
      end
    end
    return true
  end)
end

-- use -------------------------------------------------------------------------------------

-- The block at a side as text: name plus its state, so "wheat age 3" differs from "wheat age 4".
local function blockSig(info)
  local parts = { info.name }
  if type(info.state) == "table" then
    local keys = {}
    for k in pairs(info.state) do
      keys[#keys + 1] = tostring(k)
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
      parts[#parts + 1] = k .. "=" .. tostring(info.state[k])
    end
  end
  return table.concat(parts, ";")
end

-- Right-click with an item: turtle.place also uses bone meal, buckets and the like on the
-- block in front. A resumed use is repeated only while the block still looks as it did
-- before the step; if it changed, the use happened.
function M.use(r, s, resume)
  local t, d = r.ctx.turtle, DIRS[s.dir]
  local seen, info = t[d.inspect]()
  local sig = seen and type(info) == "table" and type(info.name) == "string" and blockSig(info) or AIR
  if resume and r.st.before and r.st.before.block ~= nil then
    if sig ~= r.st.before.block then
      return true
    end
  else
    r.st.before = { count = 0, block = sig }
    local saved, sf = save(r)
    if not saved then
      return saved, sf
    end
  end
  local slot, sf
  if s.item then
    slot, sf = route_steps.itemSlot(r, s.item)
  elseif t.getItemCount(t.getSelectedSlot()) > 0 then
    slot = t.getSelectedSlot()
  end
  if not slot then
    return false, sf or { reason = "missing_item" }
  end
  t.select(slot)
  local ok, why = t[d.place]()
  if not ok then
    return fail("use_failed", { detail = why })
  end
  return true
end

return M
