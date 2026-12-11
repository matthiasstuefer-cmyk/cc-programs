-- tree_farm inventory helpers (scan and count come from turtle_lib.inventory): scan, count, deliver (down into the delivery chest only), refuel (species logs only).
local species = require("tree_farm.species")

local inventory = require("turtle_lib.inventory")

local M = { scan = inventory.scan, count = inventory.count }

local slotCount = inventory.slotCount

function M.saplingSet(record)
  local set = {}
  for _, name in ipairs(record.saplings) do
    set[name] = true
  end
  return set
end

-- Species records cover supported and configured saplings, even without item tag data.
function M.isSapling(item)
  return item and ((item.tags and item.tags["minecraft:saplings"]) or species.byItem(item.name) ~= nil)
end

function M.saplings(scan, record)
  local set = M.saplingSet(record)
  return M.count(scan, function(s) return set[s.name] end)
end

function M.logs(scan, record)
  return M.count(scan, function(s) return record.logs[s.name] end)
end

-- The one "is there an inventory on this side" check (the collector behind, "back"; the delivery chest is
-- chestBelow). true / false by peripheral.hasType; nil when the API is missing (cannot tell).
function M.hasInventoryAt(peripheral, side)
  if type(peripheral) == "table" and type(peripheral.hasType) == "function" then
    return peripheral.hasType(side, "inventory") == true
  end
  return nil
end

-- true when an inventory (the delivery chest) is directly below the turtle: peripheral.hasType when the API is there
-- (spec "Preflight", unverified in every CC version), else inspectDown naming a chest or barrel. The name fallback
-- is only for a missing API, never a second opinion against it. inventory.deliver uses dropDown, which puts items
-- on the ground when nothing is below, so every caller asks this first.
function M.chestBelow(turtle, peripheral)
  if type(peripheral) == "table" and type(peripheral.hasType) == "function" then
    return peripheral.hasType("bottom", "inventory") == true
  end
  local found, info = turtle.inspectDown()
  local name = found and type(info) == "table" and info.name
  return type(name) == "string" and (name:match("[:_]chest$") ~= nil or name:match(":barrel$") ~= nil)
end

-- Drops everything down into the delivery chest except saplings and
-- keepLogs species logs. Never drop()/dropUp(): items are never put on the ground. A refused or partial drop
-- returns "delivery_full" at once with the rest kept. Returns "ok" | "delivery_full", itemsDelivered.
function M.deliver(turtle, record, keepLogs)
  local scan = M.scan(turtle)
  local keepLog = keepLogs or 0
  local previous = turtle.getSelectedSlot()
  local delivered = 0
  local result = "ok"
  for i = 1, scan.size do
    local s = scan.slots[i]
    if s then
      local keep = 0
      if M.isSapling(s) then
        keep = s.count
      elseif record.logs[s.name] then
        keep = math.min(s.count, keepLog)
        keepLog = keepLog - keep
      end
      local want = s.count - keep
      if want > 0 then
        turtle.select(i)
        turtle.dropDown(want)
        local gone = s.count - turtle.getItemCount(i)
        delivered = delivered + gone
        if gone < want then
          result = "delivery_full"
          break
        end
      end
    end
  end
  turtle.select(previous)
  return result, delivered
end

-- Burns species logs one at a time until the fuel level reaches targetFuel. Returns fuelNow, logFuel
-- (logFuel measured from the first burn, else the passed value). Unlimited fuel burns nothing.
function M.refuel(turtle, record, targetFuel, logFuel)
  local fuel = turtle.getFuelLevel()
  if fuel == "unlimited" then
    return fuel, logFuel
  end
  local previous = turtle.getSelectedSlot()
  local measured = false
  local size = slotCount(turtle)
  for i = 1, size do
    while fuel < targetFuel do
      local d = turtle.getItemCount(i) > 0 and turtle.getItemDetail(i)
      if not d or not record.logs[d.name] then
        break
      end
      turtle.select(i)
      if not turtle.refuel(1) then
        break
      end
      local after = turtle.getFuelLevel()
      if not measured then
        measured = true
        if after > fuel then
          logFuel = after - fuel
        end
      end
      fuel = after
    end
    if fuel >= targetFuel then
      break
    end
  end
  turtle.select(previous)
  return fuel, logFuel
end

return M
