-- ranch.screen: every line the ranch shows, on the board and on the network. screen.model is pure (a service view in, a board
-- patch and a presence patch out); Screen keeps the recent notices and the keys. Drawing is ui_lib's: this file names roles and
-- states, never a colour, and item names go through ui_lib.text.prettyName.
--   screen.new(board, presence | nil, updateLines, queueRequest) -> Screen
--   screen.model(view, updateLines, queueRequest) -> BoardPatch, PresencePatch
--   s:show(view)                  one board set and one presence set; the same view again changes and draws nothing
--   s:note(heading, text, role)   a notice of the program's own (a setup result), kept with the recent ones
-- Keys are always bound, whatever buttons fit: S setup, B breed, P pause / resume, R retry, V recover. A button or a key only
-- queues a request for the worker; nothing on the network can queue one (the presence is a status, never a control).
local text = require("ui_lib.text")
local layout = require("ui_lib.layout")
local species = require("ranch.species")

local M = {}

M.MAX_NOTICES = 4
local HEADING = 22 -- the longest heading that fits the 26-column minimum screen whole

local SIDE = { bottom = "below", top = "above", front = "ahead", back = "behind", left = "left", right = "right" }

local ACTIVITY = {
  idle = "Idle at the dock", starting = "Starting", outbound = "Walking to the pens", feeding = "Feeding", milking = "Milking",
  shearing = "Shearing", checking = "Checking the collector", returning = "Walking home", delivering = "Delivering",
  paused = "Paused", docking = "Docking", collecting = "Collecting",
}

local OK_HEADINGS = {
  delivered = "Delivered", paired = "Both breeders fed", checked = "Herd checked", hold_cleared = "Hold cleared",
  settled = "Settled", milked = "Milked", reconfigured = "Setup changed", picked_up = "Picked up", observed = "Herd observed",
  counted = "Herd counted", confirmed = "Confirmed", cleared = "Cleared", config_restored = "Config restored",
  config_unsaved = "Config not saved",
}

local function humanize(code)
  local s = tostring(code or "unknown"):gsub("_", " ")
  return (s:gsub("^%l", string.upper))
end

local function side(detail)
  return detail and SIDE[detail.side] or nil
end

local function item(detail, key)
  local id = detail and detail[key or "itemId"]
  if type(id) ~= "string" or id == "" then return nil end
  return text.prettyName(id)
end

local function where(view, detail)
  local n = detail and detail.station
  if type(n) ~= "number" then n = view.station end
  if type(n) == "number" and n > 0 then return "at post " .. n end
  return nil
end

local function join(...)
  local out = {}
  -- a nil part (an absent heading or detail) is skipped, never the end of the list
  for i = 1, select("#", ...) do
    local part = select(i, ...)
    if part ~= nil and part ~= "" then out[#out + 1] = part end
  end
  return table.concat(out, " ")
end

-- code -> function(view, detail) -> heading, text, role. The text names the exact cell or receiver and what the operator does.
local BLOCKERS = {
  route_blocked = function(view, d)
    if d and d.reason == "low_fuel" then
      return "Low fuel", join(where(view, d) or "On the route", "- the turtle needs", tostring(d.amount or "more"),
        "fuel for the way out and back. Put fuel in the turtle, then Retry."), "active"
    end
    local what = d and d.reason and humanize(d.reason):lower() or "something in the way"
    local thing = item(d)
    return "Route blocked", join(where(view, d) or "On the route", "-", what .. (thing and (", " .. thing) or "") .. ".",
      "Clear the way, then Retry."), "active"
  end,
  need_fuel = function(view, d)
    return "Needs fuel", join("Fuel", tostring(view.fuel or "?"), "of", tostring(view.floor or "?") .. ".",
      "Put fuel in the turtle, then Retry."), "active"
  end,
  need_items = function(view, d)
    local thing = item(d) or "supplies"
    local amount = d and type(d.amount) == "number" and (tostring(d.amount) .. " ") or ""
    return "Needs " .. thing, join("Put", amount .. thing, "in the turtle, then Retry."), "active"
  end,
  inventory_full = function(view, d)
    return "Inventory full", "Empty the turtle's slots, then Retry.", "active"
  end,
  delivery_full = function(view, d)
    return "Delivery chest full", join("Chest", side(d) or "below", "is full. Make room, then Retry."), "active"
  end,
  collector_full = function(view, d)
    return "Collector full", join("Chest", side(d) or "right", "is full. Make room, then Retry."), "active"
  end,
  pose_unknown = function(view, d)
    return "Position lost", "Press Recover: read F3 or confirm the dock.", "bad"
  end,
  unknown_pose = function(view, d)
    return "Position lost", "Press Recover: read F3 or confirm the dock.", "bad"
  end,
  pending_invalid = function(view, d)
    return "Move unclear", "Press Recover to say where the turtle stands.", "bad"
  end,
  save_failed = function(view, d)
    return "Save failed", join("Could not save", d and d.why and (d.why .. ".") or "the state.",
      "Fix the disk, then Retry."), "bad"
  end,
  herd_hold = function(view, d)
    return "Herd check needed", join(where(view, d) or "The herd", "- press Recover and count the animals."), "active"
  end,
  population_full = function(view, d)
    return "Pen is full", "The pen is at its cap. Remove animals or raise the cap in Setup.", "active"
  end,
  feed_uncertain = function(view, d)
    return "Feed unclear", join(where(view, d) or "", "- press Recover to check the herd."), "bad"
  end,
  station_miss = function(view, d)
    return "No animal there", join("Nothing to work", where(view, d) or "here", "- check the pen, then Retry."), "active"
  end,
  -- the codes only Recover clears (see RECOVER): what stopped, what to look at
  delivery_unconfirmed = function(view, d)
    return "Delivery unconfirmed", join("A drop into the chest could not be confirmed", item(d) and ("(" .. item(d) .. ")") or nil,
      "- look in the chest, then press Recover."), "bad"
  end,
  repeated_miss = function(view, d)
    return "Post on hold", join(where(view, d) or "A post", "gave nothing three times in a row. Check the animal (a sheep needs grass",
      "to grow wool back), then press Recover and review it."), "bad"
  end,
  tool_uncertain = function(view, d)
    return "Shears unclear", join(where(view, d) or "A post", "- the shears changed in a way nothing explains. Check them,",
      "then press Recover and review it."), "bad"
  end,
  -- no hold is saved for these two: the next pass looks again, and nothing needs Recover
  milk_uncertain = function(view, d)
    return "Milk unclear", join(where(view, d) or "A post", "- the milk or buckets could not be read. Check the pack;",
      "the next pass looks again."), "bad"
  end,
  shear_uncertain = function(view, d)
    return "Wool unclear", join(where(view, d) or "A post", "- the wool or shears could not be read. Check the pack;",
      "the next pass looks again."), "bad"
  end,
  pickup_unexpected = function(view, d)
    return "Pack changed", join(where(view, d) or "A post", "- a slot changed in a way nothing explains. Check the pack,",
      "then press Recover and review it."), "bad"
  end,
  unexpected_change = function(view, d)
    return "Unexpected change", join(where(view, d) or "A post", "- the pack changed in a way nothing explains. Check it,",
      "then press Recover and review it."), "bad"
  end,
  water_bucket = function(view, d)
    return "Water Bucket aboard", join(where(view, d) or "A post", "- the bucket scooped water. Check the work cell is dry,",
      "then press Recover and review it."), "bad"
  end,
  fixture_fault = function(view, d)
    return "Evidence fault", join(where(view, d) or "A post", "- the tested layout could not read the result. Press Recover and review it."), "bad"
  end,
  product_hold = function(view, d)
    return "Product on hold", join(where(view, d) or "A post", "- held for review. Check the animal and the pack, then press Recover",
      "and review it."), "bad"
  end,
  need_peripheral = function(view, d)
    return "Needs a peripheral", "Attach it, then Retry.", "active"
  end,
}

local function stateRole(state)
  if state == "error" then return "bad" end
  if state == "wait" then return "active" end
  return "text"
end

local function codeHeading(code, text_)
  local h = humanize(code)
  if #h > HEADING then return "Check the module", join(h .. ".", text_) end
  return h, text_
end

-- The blocker behind a wait or error: { heading, text, role }.
-- the saved hold of a product post is the truth for Recover, whatever code the status shows
local function heldEntry(view)
  local h = view.productHold
  return type(h) == "table" and type(h[1]) == "table" and h[1] or nil
end

local function blocker(view)
  local held = heldEntry(view)
  if held and (view.code == "shear_uncertain" or view.code == "pickup_unexpected" or view.code == "pickup_uncertain") then
    local detail = {}
    for k, v in pairs(view.detail or {}) do detail[k] = v end
    detail.station = detail.station or held.station
    local make = BLOCKERS[held.code]
    if make then
      local heading, body, role = make(view, detail)
      return { heading = heading, text = body, role = role }
    end
  end
  local make = BLOCKERS[view.code]
  if make then
    local heading, body, role = make(view, view.detail)
    return { heading = heading, text = body, role = role }
  end
  local heading, body = codeHeading(view.code, view.detail and view.detail.why or nil)
  return { heading = heading, text = body, role = stateRole(view.state) }
end

local function resultNotice(view)
  local r = view.lastResult
  if type(r) ~= "table" or type(r.code) ~= "string" then return nil end
  if (view.state == "wait" or view.state == "error") and r.code == view.code then return nil end
  local heading, body = OK_HEADINGS[r.code], nil
  if not heading then heading, body = codeHeading(r.code) end
  local d = r.detail
  if d and type(d.amount) == "number" then body = join(body, tostring(d.amount) .. (item(d) and (" " .. item(d)) or "")) end
  local role = r.kind == "ok" and "good" or (r.kind == "wait" and "active" or "bad")
  return { heading = heading, text = body, role = role }
end

local function statusLine(view)
  if view.state == "wait" or view.state == "error" then
    local b = blocker(view)
    return join(b.heading, where(view, view.detail)), stateRole(view.state)
  end
  local line = ACTIVITY[view.code] or humanize(view.code)
  if view.state == "busy" then line = join(line, where(view, nil)) end
  return line, view.state == "off" and "hint" or "text"
end

local function clock(ms)
  if type(ms) ~= "number" then return nil end
  return os.date("%H:%M", math.floor(ms / 1000))
end

local function feedName(view)
  local sp = species.get(view.species)
  return sp and text.prettyName(sp.feedId) or "Feed"
end

local function countsText(view)
  local c = view.counts
  if type(c) ~= "table" or type(c.adults) ~= "number" then return "unknown", nil end
  local label = c.source == "husbandry" and "Husbandry observed" or "Operator checked"
  return string.format("%d adults, %d young", c.adults, c.young or 0), label
end

local PRODUCT = { milk = "Milk", wool = "Wool", eggs = "Eggs" }

-- The details as table items { item, value, role? } in the order they matter; the board scrolls them (Up/Down, or a tap on the
-- list's top or bottom half), so nothing is lost on a small screen.
local function detailsOf(view)
  local rows = {}
  local function add(item, value, role) rows[#rows + 1] = { item, value, role = role } end
  local c = view.counts
  if type(c) == "table" and type(c.adults) == "number" then
    if type(view.surplus) == "number" then add("Surplus", tostring(view.surplus)) end
    add("Adults", tostring(c.adults))
    add("Young", tostring(c.young or 0))
    add("Source", c.source == "husbandry" and "Core observed" or "Operator checked")
  elseif view.stations == nil or view.stations == 2 or view.censusOn then
    -- a module that cannot breed or count has no herd to show
    add("Herd", "unknown", "hint")
  end
  local product = PRODUCT[view.products]
  local nextAt = clock(view.nextProductMs)
  if nextAt then add("Next " .. (product and product:lower() or "pass"), nextAt) end
  local breedAt = clock(view.nextBreedMs)
  if breedAt and view.stations == 2 then add("Next breed", breedAt) end
  if view.fuel ~= nil then
    local value = tostring(view.fuel)
    if view.floor and view.fuel ~= "unlimited" then value = value .. " (need " .. view.floor .. ")" end
    local low = type(view.fuel) == "number" and type(view.floor) == "number" and view.fuel < view.floor
    add("Fuel", value, low and "bad" or nil)
  end
  local s = view.supplies
  if s then
    -- feed is for breeding: no qualified path feeds on a module without a pair
    if view.stations == nil or view.stations == 2 then
      add(feedName(view), tostring(s.feed or 0), (s.feed or 0) == 0 and "bad" or nil)
    end
    if view.products == "milk" then add("Buckets", tostring(s.buckets or 0)) end
    if view.products == "wool" then add("Shears", tostring(s.shears or 0)) end
  end
  if view.censusOn and view.cores then add("Census", view.cores.census == "active" and "active" or (view.cores.census == "disabled" or view.cores.census == "unavailable") and view.cores.census or "fallback") end
  if view.pickupOn and view.cores then add("Pickup", view.cores.pickup == "active" and "active" or (view.cores.pickup == "disabled" or view.cores.pickup == "unavailable") and view.cores.pickup or "fallback") end
  local r = view.lastResult
  if type(r) == "table" and type(r.code) == "string" then
    add("Last", OK_HEADINGS[r.code] or humanize(r.code), r.kind == "ok" and "good" or "hint")
  end
  return rows
end

local function valuesOf(view)
  local values = {}
  if type(view.surplus) == "number" and type(view.counts) == "table" then
    values[#values + 1] = { label = "Surplus", value = view.surplus }
    values[#values + 1] = { label = "Adults", value = view.counts.adults }
  end
  local nextAt = clock(view.nextProductMs)
  if nextAt then values[#values + 1] = { label = "Next", value = nextAt } end
  if view.fuel ~= nil then values[#values + 1] = { label = "Fuel", value = view.fuel } end
  if view.supplies and view.supplies.feed then values[#values + 1] = { label = "Feed", value = view.supplies.feed } end
  return values
end

-- the codes only Recover clears: a lost position, and the holds
local RECOVER = {
  pose_unknown = true, unknown_pose = true, pending_invalid = true, herd_hold = true, input_hold = true, product_hold = true,
  feed_uncertain = true, delivery_unconfirmed = true, repeated_miss = true, tool_uncertain = true, pickup_unexpected = true,
  unexpected_change = true, water_bucket = true, fixture_fault = true,
}

local function buttonsOf(view, queue)
  local function send(request) return function() queue(request) end end
  local list = {}
  if RECOVER[view.code] or heldEntry(view) then
    list[#list + 1] = { label = "Recover", role = "bad", fn = send("recover"), confirm = true }
  end
  if view.state == "wait" or view.state == "error" then
    list[#list + 1] = { label = "Retry", role = "active", fn = send("retry") }
  end
  if view.paused then
    list[#list + 1] = { label = "Resume", role = "good", fn = send("resume") }
  else
    list[#list + 1] = { label = "Pause", role = "text", fn = send("pause") }
  end
  if view.stations == 2 and view.state == "ok" and not view.paused then
    list[#list + 1] = { label = "Breed", role = "focus", fn = send("breed"), confirm = true }
  end
  list[#list + 1] = { label = "Setup", role = "text", fn = send("setup"), confirm = true }
  while #list > 4 do table.remove(list) end
  return list
end

local function presenceCode(code)
  if type(code) == "string" and #code <= 32 and code:find("^[%a_][%w_]*$") then return code end
  return "unknown"
end

function M.model(view, updateLines, queueRequest)
  queueRequest = queueRequest or function() end
  local line, role = statusLine(view)
  local notices = {}
  for _, l in ipairs(updateLines or {}) do notices[#notices + 1] = { heading = "Update", text = l, role = "hint" } end
  local last = resultNotice(view)
  if last then notices[#notices + 1] = last end
  if view.state == "wait" or view.state == "error" then notices[#notices + 1] = blocker(view) end
  local board = {
    title = text.prettyName(view.species) .. " ranch", state = view.state, status = { text = line, role = role },
    table = { columns = { { name = "Detail", share = 1 }, { name = "Value", width = 16 } }, items = detailsOf(view),
      empty = "Nothing to show yet." },
    notices = notices, buttons = buttonsOf(view, queueRequest), hints = "S B P R V",
  }
  local heads = {}
  for _, n in ipairs(notices) do heads[#heads + 1] = { heading = n.heading, role = n.role } end
  local presence = {
    state = view.state, code = presenceCode(view.code), text = line, notices = heads, values = valuesOf(view),
  }
  return board, presence
end

local Screen = {}
Screen.__index = Screen

local function keyOf(n) return n.heading .. "\0" .. tostring(n.text) end

function M.new(board, presence, updateLines, queueRequest)
  local self = setmetatable({
    board = board, presence = presence, updateLines = updateLines or {}, queue = queueRequest or function() end,
    history = {}, paused = false,
  }, Screen)
  local function key(char, fn) board:onKey(char, fn) end
  key("s", function() self.queue("setup") end)
  key("b", function() self.queue("breed") end)
  key("p", function() self.queue(self.paused and "resume" or "pause") end)
  key("r", function() self.queue("retry") end)
  key("v", function() self.queue("recover") end)
  return self
end

-- The recent notices: the current ones last, older ones before them as hints, never more than four distinct ones.
function Screen:merge(current)
  local kept = {}
  for _, old in ipairs(self.history) do
    local same = false
    for _, n in ipairs(current) do
      if keyOf(n) == keyOf(old) then same = true end
    end
    if not same then kept[#kept + 1] = { heading = old.heading, text = old.text, role = "hint" } end
  end
  for _, n in ipairs(current) do kept[#kept + 1] = { heading = n.heading, text = n.text, role = n.role } end
  while #kept > M.MAX_NOTICES do table.remove(kept, 1) end
  self.history = kept
  return kept
end

function Screen:apply(view, extra)
  local board, presence = M.model(view, self.updateLines, self.queue)
  local current = board.notices
  if extra then current[#current + 1] = extra end
  local merged = self:merge(current)
  local heads = {}
  for _, n in ipairs(merged) do heads[#heads + 1] = { heading = n.heading, role = n.role } end
  presence.notices = heads
  board.notices = self:fit(board, merged)
  self.paused = view.paused == true
  self.view = view
  if self.presence then pcall(self.presence.set, self.presence, presence) end
  self.board:set(board)
end

-- The notices this screen can show whole beside its buttons: the oldest are left off the board (not the history, and not the
-- presence) until the layout keeps every button, every notice whole and at least one scrollable detail row, so neither the
-- controls nor the details vanish behind old notices.
function Screen:fit(patch, merged)
  local list = {}
  for i, n in ipairs(merged) do list[i] = n end
  local called, w, h = pcall(self.board.term.getSize)
  if not called or type(w) ~= "number" then return list end
  while #list > 1 do
    patch.notices = list
    local planned, plan = pcall(layout.plan, patch, w, h, { page = 1, scroll = 0 })
    local rows = planned and plan.list and plan.list.kind == "table" and plan.list.last >= plan.list.first
    if not planned or (plan.buttonsDropped == 0 and plan.noticesDropped == 0 and rows) then break end
    table.remove(list, 1)
  end
  return list
end

function Screen:show(view)
  self:apply(view)
end

function Screen:note(heading, body, role)
  if not self.view then return end
  self:apply(self.view, { heading = heading, text = body, role = role or "text" })
end

return M
