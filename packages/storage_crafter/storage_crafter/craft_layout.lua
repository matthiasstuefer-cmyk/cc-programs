-- One-off recipes for the storage crafter (cc_storage_terminal mod): turns the recipe viewer's layout
-- (the 6th argument of terminal_craft) into a craft record the planner and the job runner understand.
-- Use it with: local layout = require("storage_crafter.craft_layout")
-- A layout is { shaped = boolean, slots = { [position 1..9] = { itemId, ... } }, truncated = true? }:
-- every slot lists the items it accepts (a tag such as "any planks" is a list), in the recipe's order.
-- A slot is crafted with ONE of its items. The choice is made here, per group of slots with the same
-- alternatives, from the free stock (what is in storage minus other jobs' reservations) and from what
-- the taught recipes could make: the most stocked item that covers the need, else one that can be
-- crafted, else the first id, whose shortage the planner then reports.
-- The record has the taught record's shape (storage_crafter.recipes) so it is saved by the same code;
-- what the layout cannot know (the output's stack size, the byproducts) is filled in by the job runner
-- from the first craft's reply (craft_jobs, `provisional`).
local planner = require("storage_crafter.craft_planner")
local recipes = require("storage_crafter.recipes")
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.MAX_SLOT_ITEMS = 64 -- the mod's cap per slot
local CRAFTABLE_CAP = 1024 -- how many of an alternative the choice looks for through taught recipes

local function isCell(position)
  return type(position) == "number" and position == math.floor(position) and position >= 1 and position <= 9
end

-- The item ids of one slot, or nil when it is not a list of 1..MAX_SLOT_ITEMS short strings.
local function validItems(list)
  if type(list) ~= "table" or #list < 1 or #list > M.MAX_SLOT_ITEMS then return false end
  local count = 0
  for index, id in pairs(list) do
    if type(index) ~= "number" or type(id) ~= "string" or id == "" or #id + 1 > recipes.MAX_KEY then return false end
    count = count + 1
  end
  return count == #list
end

-- Returns the sorted positions of a well-formed layout, or nil.
local function positions(layout)
  if type(layout) ~= "table" or type(layout.slots) ~= "table" then return nil end
  local list = {}
  for position, items in pairs(layout.slots) do
    if not isCell(position) or not validItems(items) then return nil end
    list[#list + 1] = position
  end
  if #list == 0 then return nil end
  table.sort(list)
  return list
end

-- Cells that share the same alternatives, in order of their first cell: { { items, cells } ... }.
local function groupsOf(layout, order)
  local groups, byKey = {}, {}
  for _, position in ipairs(order) do
    local items = layout.slots[position]
    local id = table.concat(items, "\0")
    local group = byKey[id]
    if not group then
      group = { items = items, cells = {} }
      byKey[id] = group
      groups[#groups + 1] = group
    end
    group.cells[#group.cells + 1] = position
  end
  return groups
end

-- Picks the item of one group: candidates with stock first (most stocked first), then the others by
-- what they could be made into; the first that covers `need` (net of what other groups claimed).
local function choose(book, free, group, need, claimed)
  local candidates = {}
  for order, id in ipairs(group.items) do
    local key = storage.plainKey(id)
    local stock = free(key)
    local available = stock
    if recipes.get(book, key) then
      available = math.max(stock, planner.maxCraftable(book, free, key, CRAFTABLE_CAP))
    end
    candidates[#candidates + 1] = { key = key, stock = stock, available = available - (claimed[key] or 0), order = order }
  end
  table.sort(candidates, function(a, b)
    if (a.stock > 0) ~= (b.stock > 0) then return a.stock > 0 end
    if a.stock > 0 and a.stock ~= b.stock then return a.stock > b.stock end
    if a.stock == 0 and a.available ~= b.available then return a.available > b.available end
    return a.order < b.order
  end)
  local best
  for _, candidate in ipairs(candidates) do
    if candidate.available >= need then return candidate.key end
    if best == nil or candidate.available > best.available or (candidate.available == best.available and candidate.order < best.order) then
      best = candidate
    end
  end
  return best.key
end

-- request = { layout, outputName, outputCount, player, recipeId, crafts } (crafts: how many crafts the
-- choice should cover, at least 1). Returns the record, or nil and "invalid" (not a layout this code
-- understands) or "truncated" (the mod cut a slot's alternatives, so the layout is incomplete).
function M.build(book, free, request)
  local layout = request.layout
  if type(layout) == "table" and layout.truncated == true then return nil, "truncated" end
  local order = positions(layout)
  local count = request.outputCount
  if not order or type(request.outputName) ~= "string" or request.outputName == "" or #request.outputName > recipes.MAX_KEY
      or type(count) ~= "number" or count ~= math.floor(count) or count < 1 or count > 64
      or type(request.player) ~= "string" then
    return nil, "invalid"
  end
  local crafts = math.max(1, request.crafts or 1)
  local grid, claimed = {}, {}
  for _, group in ipairs(groupsOf(layout, order)) do
    local key = choose(book, free, group, #group.cells * crafts, claimed)
    claimed[key] = (claimed[key] or 0) + #group.cells * crafts
    for _, position in ipairs(group.cells) do grid[position] = key end
  end
  local name = request.outputName
  return {
    output = { key = storage.variantKey(name, nil), name = name, count = count, maxCount = 1 },
    grid = grid, byproducts = {},
    taughtBy = request.player, taughtAt = os.epoch("utc"),
    recipeId = type(request.recipeId) == "string" and request.recipeId or nil,
  }
end

-- A view of `book` that also holds `record`, for the planner; the book itself is not changed.
function M.overlay(book, record)
  return {
    version = book.version, readOnly = true,
    recipes = setmetatable({ [record.output.key] = record }, { __index = book.recipes }),
  }
end

-- Marks the plan's steps that use `record` as provisional (see craft_jobs.submit).
function M.markProvisional(plan, record)
  for _, step in ipairs(plan.steps) do
    if step.record == record then step.provisional = true end
  end
end

return M
