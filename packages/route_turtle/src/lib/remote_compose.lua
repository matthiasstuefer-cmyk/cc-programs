-- Pocket remote, pure part: the forms the pocket fills to compose job steps and
-- conditions, the text it shows for them, job input prompts from declarations, and the
-- "run at" job. No screen and no network here (remote_forms asks, this builds).
--
-- A form is { id, k, label, group, fields, fixed?, body? }. A field is { key, type, label,
-- optional?, input? (may name a job input with "$name"), when?(answers), ... }. Text
-- fields go through M.parse; choice, pick, bool, cond, condList, inputs and grid fields
-- are asked with menus by remote_forms. build/buildCond turn the answers into a step or
-- condition; the turtle validates it again (lib_put, run). World gotos are never checked
-- here: only the turtle knows its dock.
local route_util = require("src.lib.route_util")
local route_library = require("src.lib.route_library")
local route_shapes = require("src.lib.route_shapes")
local route_cond = require("src.lib.route_cond")

local M = {}
M.DIRS = { "front", "up", "down" }
M.SIDES = { "front", "back", "left", "right", "top", "bottom" }
M.MOVES = { "forward", "back", "up", "down", "turnLeft", "turnRight" }
M.COMPASS = { "north", "east", "south", "west" }
M.GROUPS = {
  { id = "move", label = "Move and places" },
  { id = "items", label = "Items and blocks" },
  { id = "logic", label = "Waits and logic" },
  { id = "inventory", label = "Inventory and craft" },
  { id = "shapes", label = "Shapes" },
}
-- One recipe grid slot (craft asks it for each of the nine slots).
M.GRID_FIELD = { key = "slot", type = "item", label = "Item", optional = true, plain = true }

local copy = route_util.copy
local isInt = route_util.isInt
local validItem = route_util.validItem
local validName = route_util.validName
local MAX_EXTENT = route_shapes.MAX_EXTENT

local function F(key, ty, label, extra)
  local f = { key = key, type = ty, label = label }
  for k, v in pairs(extra or {}) do
    f[k] = v
  end
  return f
end

local function DIR(label)
  return F("dir", "choice", label or "Direction", { choices = M.DIRS })
end

local function SIDE()
  return F("side", "choice", "Side", { choices = M.SIDES })
end

local function ITEM(label, extra)
  local e = { input = true }
  for k, v in pairs(extra or {}) do
    e[k] = v
  end
  return F("item", "item", label, e)
end

local function EXTENT(key, label, extra)
  local e = { min = 1, max = MAX_EXTENT, input = true }
  for k, v in pairs(extra or {}) do
    e[k] = v
  end
  return F(key, "int", label, e)
end

local function pulse(a)
  return a.mode == "pulse"
end

M.STEPS = {
  { id = "goto", k = "goto", group = "move", label = "Go to a place", fields = { F("place", "pick", "Place", { kind = "places" }) } },
  { id = "gotoWorld", k = "goto", group = "move", label = "Go to F3 x y z", fields = {
    F("world", "coords", "F3 coordinates x y z"),
    F("facing", "choice", "Face afterwards", { choices = M.COMPASS, optional = true }) } },
  { id = "pattern", k = "pattern", group = "move", label = "Run a pattern", fields = { F("name", "pick", "Pattern", { kind = "patterns" }) } },
  { id = "move", k = "move", group = "move", label = "One move", fields = { F("op", "choice", "Move", { choices = M.MOVES }) } },
  { id = "take", k = "take", group = "items", label = "Take items", fields = { DIR("Take from"),
    F("amount", "amount", "Amount: all or a number", { input = true }), ITEM("Item (blank: any)", { optional = true }) } },
  { id = "drop", k = "drop", group = "items", label = "Drop items", fields = { DIR("Drop to"),
    F("amount", "amount", "Amount: all or a number", { input = true }), ITEM("Item (blank: any)", { optional = true }) } },
  { id = "dig", k = "dig", group = "items", label = "Dig", fields = { DIR(), ITEM("Only this block (blank: any)", { optional = true }) } },
  { id = "place", k = "place", group = "items", label = "Place a block", fields = { DIR(), ITEM("Item (blank: selected)", { optional = true }) } },
  { id = "use", k = "use", group = "items", label = "Use item on block", fields = { DIR(), ITEM("Item (blank: selected)", { optional = true }) } },
  { id = "attack", k = "attack", group = "items", label = "Attack", fields = { DIR(), ITEM("Only this (blank: any)", { optional = true }) } },
  { id = "equip", k = "equip", group = "items", label = "Equip a tool", fields = {
    F("side", "choice", "Side", { choices = { "left", "right" } }), ITEM("Tool item") } },
  { id = "refuel", k = "refuel", group = "items", label = "Refuel", fields = {
    F("min", "int", "Refuel to at least", { min = 0, default = "0", input = true }),
    F("place", "pick", "Fuel place", { kind = "places", optional = true }) } },
  { id = "redstone", k = "redstone", group = "logic", label = "Redstone output", fields = { SIDE(),
    F("mode", "choice", "Mode", { choices = { "on", "off", "pulse" } }),
    F("secs", "number", "Pulse seconds", { min = 0, max = route_library.MAX_PULSE_SECS, when = pulse, input = true }) } },
  { id = "waitTime", k = "wait", fixed = { what = "time" }, group = "logic", label = "Wait seconds", fields = {
    F("secs", "number", "Seconds", { min = 0, max = route_library.MAX_WAIT_SECS, input = true }) } },
  { id = "waitRedstone", k = "wait", fixed = { what = "redstone" }, group = "logic", label = "Wait for redstone", fields = {
    SIDE(), F("state", "bool", "Wait until it is", { labels = { "on", "off" } }) } },
  { id = "waitUntil", k = "wait", group = "logic", label = "Wait until...", fields = { F("untilCond", "cond", "Wait until"),
    F("timeout", "number", "Timeout s (blank: none)", { optional = true, min = 0, max = route_library.MAX_WAIT_SECS }) } },
  { id = "repeat", k = "repeat", body = true, group = "logic", label = "Repeat block", fields = {
    F("maxRounds", "int", "Rounds (blank: until)", { optional = true, min = 1, max = route_library.MAX_ROUNDS }),
    F("untilCond", "cond", "Stop when", { optional = true }) } },
  { id = "if", k = "if", body = true, group = "logic", label = "Only if... block", fields = { F("cond", "cond", "Only if") } },
  { id = "call", k = "call", group = "logic", label = "Call a program", fields = { F("job", "pick", "Program", { kind = "jobs" }),
    F("inputs", "inputs", "Inputs") } },
  { id = "note", k = "note", group = "logic", label = "Log a note", fields = {
    F("text", "text", "Note text", { max = route_library.MAX_NOTE }) } },
  { id = "select", k = "select", group = "inventory", label = "Select slot/item", fields = {
    F("what", "slotOrItem", "Slot 1-16 or item") } },
  { id = "transfer", k = "transfer", group = "inventory", label = "Move between slots", fields = {
    F("from", "slotOrItem", "From slot or item", { wrapItem = true }),
    F("to", "int", "To slot", { min = 1, max = route_util.SLOTS }),
    F("count", "amount", "Count: all or 1-64", { max = route_library.MAX_STACK }) } },
  { id = "keepFree", k = "keepFree", group = "inventory", label = "Keep slots free", fields = {
    F("slots", "int", "Slots to keep free", { min = 1, max = route_util.SLOTS }), DIR("Dump the rest") } },
  { id = "dumpExcept", k = "dumpExcept", group = "inventory", label = "Dump all except", fields = {
    F("items", "itemList", "Keep (items, commas)"), DIR("Dump to"),
    F("dropFuel", "bool", "Drop fuel too?", { labels = { "yes", "no" } }) } },
  { id = "craft", k = "craft", group = "inventory", label = "Craft", fields = {
    F("count", "int", "Crafts", { min = 1, max = route_library.MAX_STACK }), F("grid", "grid", "Recipe grid") } },
  { id = "digBox", k = "digBox", group = "shapes", label = "Dig a box", fields = { EXTENT("forward", "Forward"),
    EXTENT("right", "Right"), EXTENT("up", "Up (negative: down)", { min = -MAX_EXTENT, nonzero = true }) } },
  { id = "buildBox", k = "buildBox", group = "shapes", label = "Build a box", fields = { EXTENT("forward", "Forward"),
    EXTENT("right", "Right"), EXTENT("up", "Up"), ITEM("Block item or #tag"),
    F("kind", "choice", "Kind", { choices = { "fill", "walls", "floor" } }),
    F("hollow", "bool", "Hollow?", { labels = { "yes", "no" } }) } },
  { id = "followVein", k = "followVein", group = "shapes", label = "Follow a vein", fields = {
    F("match", "item", "Block or #tag", { input = true }),
    F("maxBlocks", "int", "Most blocks", { min = 1, max = route_shapes.MAX_VEIN_BLOCKS, input = true }),
    F("maxDistance", "int", "Most distance", { min = 1, max = route_shapes.MAX_VEIN_DISTANCE, input = true }) } },
  { id = "blueprint", k = "blueprint", group = "shapes", label = "Build a blueprint", fields = {
    F("name", "pick", "Blueprint", { kind = "blueprints" }) } },
}

M.CONDS = {
  { id = "invAtLeast", k = "inv", label = "Inventory has >= N", fields = { DIR(), ITEM("Item (blank: any)", { optional = true }),
    F("atLeast", "int", "At least", { min = 0, input = true }) } },
  { id = "invAtMost", k = "inv", label = "Inventory has <= N", fields = { DIR(), ITEM("Item (blank: any)", { optional = true }),
    F("atMost", "int", "At most", { min = 0, input = true }) } },
  { id = "invFillAtLeast", k = "inv", label = "Inventory fill >= %", fields = { DIR(),
    F("fillAtLeast", "int", "Fill at least %", { min = 0, max = 100, input = true }) } },
  { id = "invFillAtMost", k = "inv", label = "Inventory fill <= %", fields = { DIR(),
    F("fillAtMost", "int", "Fill at most %", { min = 0, max = 100, input = true }) } },
  { id = "invHas", k = "inv", label = "Inventory has item", fields = { DIR(), ITEM("Item or #tag"),
    F("present", "bool", "Has it?", { labels = { "has some", "has none" } }) } },
  { id = "blockIs", k = "block", label = "Block is", fields = { DIR(), F("is", "item", "Block or #tag") } },
  { id = "blockIsNot", k = "block", label = "Block is not", fields = { DIR(), F("isNot", "item", "Block or #tag") } },
  { id = "blockAppeared", k = "block", fixed = { appeared = true }, label = "Block appears", fields = { DIR() } },
  { id = "blockChanged", k = "block", fixed = { changed = true }, label = "Block changes", fields = { DIR() } },
  { id = "redstone", k = "redstone", label = "Redstone input", fields = { SIDE(),
    F("on", "bool", "Signal", { labels = { "on", "off" } }) } },
  { id = "fuelBelow", k = "fuel", label = "Fuel below", fields = { F("below", "int", "Fuel below", { min = 0, input = true }) } },
  { id = "rounds", k = "rounds", label = "Rounds done", fields = { F("atLeast", "int", "Rounds at least", { min = 0, input = true }) } },
  { id = "elapsed", k = "elapsed", label = "Seconds passed", fields = {
    F("secs", "number", "Seconds", { min = 0, input = true }) } },
  { id = "any", k = "any", label = "Any of...", fields = { F("conds", "condList", "Any of") } },
  { id = "all", k = "all", label = "All of...", fields = { F("conds", "condList", "All of") } },
  { id = "not", k = "not", label = "Not...", fields = { F("cond", "cond", "Not") } },
}
M.MAX_CONDS = route_cond.MAX_CONDS

local function index(list)
  local out = {}
  for _, spec in ipairs(list) do
    out[spec.id] = spec
  end
  return out
end
local STEP_BY_ID, COND_BY_ID = index(M.STEPS), index(M.CONDS)

function M.step(id)
  return STEP_BY_ID[id]
end

function M.cond(id)
  return COND_BY_ID[id]
end

-- The form id a step was made with (for changing it), or nil.
function M.formOf(s)
  if type(s) ~= "table" then
    return nil
  elseif s.k == "goto" then
    return s.world ~= nil and "gotoWorld" or "goto"
  elseif s.k == "wait" then
    return s.what == "time" and "waitTime" or s.what == "redstone" and "waitRedstone" or "waitUntil"
  end
  return STEP_BY_ID[s.k] and s.k or nil
end

-- Forms of a group, in menu order.
function M.stepsIn(group)
  local out = {}
  for _, spec in ipairs(M.STEPS) do
    if spec.group == group then
      out[#out + 1] = spec
    end
  end
  return out
end

-- Fields that apply with the answers so far.
function M.active(field, answers)
  return field.when == nil or field.when(answers) == true
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function wholeNumber(text)
  local n = tonumber(text)
  if n and isInt(n) then
    return n
  end
  return nil
end

local function range(f)
  if f.min and f.max then
    return "From " .. f.min .. " to " .. f.max .. "."
  elseif f.min then
    return "At least " .. f.min .. "."
  end
  return "At most " .. tostring(f.max) .. "."
end

local function inRange(f, n)
  return (f.min == nil or n >= f.min) and (f.max == nil or n <= f.max)
end

local ITEM_HINT = "An id like minecraft:stone, or #tag."

-- Parses a text field. Returns true, value (nil for a blank optional field), or false, hint.
function M.parse(f, text)
  text = trim(text)
  if text == "" then
    if f.optional then
      return true, nil
    end
    return false, "Required."
  end
  if f.input and text:sub(1, 1) == "$" then
    local name = text:sub(2)
    if validName(name) then
      return true, { input = name }
    end
    return false, "$ then a job input name."
  end
  local ty = f.type
  if ty == "int" or ty == "number" then
    local n = ty == "int" and wholeNumber(text) or tonumber(text)
    if not n or n ~= n or n == math.huge or n == -math.huge then
      return false, ty == "int" and "A whole number." or "A number."
    end
    if not inRange(f, n) then
      return false, range(f)
    end
    if f.nonzero and n == 0 then
      return false, "Not 0."
    end
    return true, n
  elseif ty == "amount" then
    if text:lower() == "all" then
      return true, "all"
    end
    local n = wholeNumber(text)
    if not n or n < 1 or (f.max and n > f.max) then
      return false, "all, or 1 to " .. tostring(f.max or "any") .. "."
    end
    return true, n
  elseif ty == "item" then
    local v = text:lower()
    if not validItem(v) or (f.plain and v:sub(1, 1) == "#") then
      return false, f.plain and "An id like minecraft:stone." or ITEM_HINT
    end
    return true, v
  elseif ty == "text" then
    local max = f.max or route_library.MAX_NOTE
    if #text > max then
      return false, "At most " .. max .. " characters."
    end
    return true, text
  elseif ty == "name" then
    if not validName(text) then
      return false, "Letters, digits, _ or -, up to " .. route_util.MAX_NAME .. "."
    end
    return true, text
  elseif ty == "coords" then
    local x, y, z = text:match("^(-?%d+)[%s,]+(-?%d+)[%s,]+(-?%d+)$")
    if not x then
      return false, "Three whole numbers: x y z."
    end
    return true, { x = tonumber(x), y = tonumber(y), z = tonumber(z) }
  elseif ty == "slotOrItem" then
    local n = wholeNumber(text)
    if n then
      if n < 1 or n > route_util.SLOTS then
        return false, "Slot 1 to " .. route_util.SLOTS .. "."
      end
      return true, n
    end
    local v = text:lower()
    if not validItem(v) then
      return false, "A slot number, or " .. ITEM_HINT
    end
    return true, f.wrapItem and { item = v } or v
  elseif ty == "itemList" then
    local out = {}
    for part in text:gmatch("[^,%s]+") do
      local v = part:lower()
      if not validItem(v) then
        return false, "Not an item: " .. part
      end
      out[#out + 1] = v
    end
    if #out == 0 or #out > route_library.MAX_ITEM_LIST then
      return false, "1 to " .. route_library.MAX_ITEM_LIST .. " items."
    end
    return true, out
  end
  return false, "Cannot type this field."
end

-- Builds a step or condition from a form and its answers. Returns the table, or nil, reason.
local function fromForm(spec, answers)
  local out = copy(spec.fixed or {})
  out.k = spec.k
  for _, f in ipairs(spec.fields) do
    if M.active(f, answers) then
      local v = answers[f.key]
      if v == nil and not f.optional and f.type ~= "inputs" then
        return nil, "Missing: " .. f.label
      end
      out[f.key] = copy(v)
    end
  end
  return out
end

function M.build(id, answers)
  local spec = STEP_BY_ID[id]
  if not spec then
    return nil, "unknown step " .. tostring(id)
  end
  answers = answers or {}
  local s, err = fromForm(spec, answers)
  if not s then
    return nil, err
  end
  if id == "select" then
    s.what = nil
    if type(answers.what) == "number" then
      s.slot = answers.what
    else
      s.item = answers.what
    end
  elseif id == "call" then
    s.inputs = copy(answers.inputs or {})
  elseif id == "repeat" and s.maxRounds == nil and s.untilCond == nil then
    return nil, "Give rounds or a stop condition."
  end
  if spec.body then
    s.steps = {}
  end
  return s
end

function M.buildCond(id, answers)
  local spec = COND_BY_ID[id]
  if not spec then
    return nil, "unknown condition " .. tostring(id)
  end
  return fromForm(spec, answers or {})
end

-- Text ----------------------------------------------------------------------------------

local function short(v)
  if type(v) == "table" then
    if type(v.input) == "string" then
      return "$" .. v.input
    elseif type(v.item) == "string" then
      return short(v.item)
    end
    return "?"
  elseif type(v) == "string" then
    return (v:gsub("^minecraft:", ""))
  end
  return tostring(v)
end
M.short = short

function M.describeCond(c)
  if type(c) ~= "table" then
    return "?"
  end
  local k = c.k
  if k == "inv" then
    local parts = { tostring(c.dir) }
    if c.item ~= nil then
      parts[#parts + 1] = short(c.item)
    end
    if c.atLeast ~= nil then
      parts[#parts + 1] = ">=" .. short(c.atLeast)
    end
    if c.atMost ~= nil then
      parts[#parts + 1] = "<=" .. short(c.atMost)
    end
    if c.fillAtLeast ~= nil then
      parts[#parts + 1] = "fill>=" .. short(c.fillAtLeast) .. "%"
    end
    if c.fillAtMost ~= nil then
      parts[#parts + 1] = "fill<=" .. short(c.fillAtMost) .. "%"
    end
    if c.present ~= nil then
      parts[#parts + 1] = c.present and "has" or "none"
    end
    return "inv " .. table.concat(parts, " ")
  elseif k == "block" then
    local what = c.is ~= nil and ("is " .. short(c.is)) or c.isNot ~= nil and ("not " .. short(c.isNot))
      or c.appeared and "appears" or c.changed and "changes" or "?"
    return tostring(c.dir) .. " " .. what
  elseif k == "redstone" then
    return "rs " .. tostring(c.side) .. (c.on and " on" or " off")
  elseif k == "fuel" then
    return "fuel < " .. short(c.below)
  elseif k == "rounds" then
    return "rounds >= " .. short(c.atLeast)
  elseif k == "elapsed" then
    return short(c.secs) .. " s passed"
  elseif k == "any" or k == "all" then
    local parts = {}
    for i, sub in ipairs(type(c.conds) == "table" and c.conds or {}) do
      parts[i] = M.describeCond(sub)
    end
    return k .. "(" .. table.concat(parts, "; ") .. ")"
  elseif k == "not" then
    return "not " .. M.describeCond(c.cond)
  end
  return tostring(k)
end

local function count(list)
  return type(list) == "table" and #list or 0
end

function M.describeStep(s)
  if type(s) ~= "table" then
    return "?"
  end
  local k = s.k
  if k == "goto" then
    if type(s.world) == "table" then
      return "goto " .. tostring(s.world.x) .. "," .. tostring(s.world.y) .. "," .. tostring(s.world.z)
        .. (s.facing and (" " .. s.facing) or "")
    end
    return "goto " .. tostring(s.place)
  elseif k == "pattern" or k == "blueprint" then
    return k .. " " .. tostring(s.name)
  elseif k == "move" then
    return "move " .. tostring(s.op)
  elseif k == "take" or k == "drop" then
    return k .. " " .. tostring(s.dir) .. " " .. short(s.amount) .. (s.item ~= nil and (" " .. short(s.item)) or "")
  elseif k == "dig" or k == "place" or k == "use" or k == "attack" then
    return k .. " " .. tostring(s.dir) .. (s.item ~= nil and (" " .. short(s.item)) or "")
  elseif k == "equip" then
    return "equip " .. tostring(s.side) .. " " .. short(s.item)
  elseif k == "refuel" then
    return "refuel " .. short(s.min) .. (s.place and (" at " .. tostring(s.place)) or "")
  elseif k == "redstone" then
    return "rs " .. tostring(s.side) .. " " .. tostring(s.mode) .. (s.mode == "pulse" and (" " .. short(s.secs) .. "s") or "")
  elseif k == "wait" then
    if s.what == "time" then
      return "wait " .. short(s.secs) .. "s"
    elseif s.what == "redstone" then
      return "wait rs " .. tostring(s.side) .. (s.state and " on" or " off")
    elseif s.untilCond ~= nil then
      return "wait until " .. M.describeCond(s.untilCond)
    end
    return "wait " .. tostring(s.what)
  elseif k == "repeat" then
    local rule = s.maxRounds ~= nil and ("x" .. short(s.maxRounds)) or ""
    if s.untilCond ~= nil then
      rule = rule .. " until " .. M.describeCond(s.untilCond)
    end
    return "repeat " .. rule .. " [" .. count(s.steps) .. "]"
  elseif k == "if" then
    return "if " .. M.describeCond(s.cond) .. " [" .. count(s.steps) .. (s.elseSteps and ("/" .. count(s.elseSteps)) or "")
      .. "]"
  elseif k == "call" then
    return "call " .. tostring(s.job)
  elseif k == "note" then
    return "note " .. tostring(s.text)
  elseif k == "select" then
    return "select " .. short(s.slot or s.item)
  elseif k == "transfer" then
    return "transfer " .. short(s.from) .. ">" .. tostring(s.to) .. " " .. short(s.count)
  elseif k == "keepFree" then
    return "keep " .. tostring(s.slots) .. " free " .. tostring(s.dir)
  elseif k == "dumpExcept" then
    return "dump except " .. count(s.items) .. " " .. tostring(s.dir)
  elseif k == "craft" then
    return "craft " .. tostring(s.count)
  elseif k == "digBox" or k == "buildBox" then
    return k .. " " .. short(s.forward) .. "x" .. short(s.right) .. "x" .. short(s.up)
      .. (k == "buildBox" and (" " .. short(s.item)) or "")
  elseif k == "followVein" then
    return "vein " .. short(s.match) .. " " .. short(s.maxBlocks)
  end
  return tostring(k)
end

-- Notes and checks ------------------------------------------------------------------------

-- A repeat with a stop condition and maxRounds is fuel-checked as if all rounds run.
function M.fuelNote(s)
  if type(s) == "table" and s.k == "repeat" and s.untilCond ~= nil and isInt(s.maxRounds) then
    return "Fuel check assumes all " .. s.maxRounds .. " rounds."
  end
  return nil
end

-- The first thing the turtle would refuse for sure (an empty block or job), or nil.
function M.problems(steps, where)
  where = where or "job"
  if type(steps) ~= "table" or #steps == 0 then
    return where .. " has no steps"
  end
  for i, s in ipairs(steps) do
    if s.k == "repeat" or s.k == "if" then
      local p = M.problems(s.steps, s.k .. " (step " .. i .. ")")
      if p then
        return p
      end
      if s.elseSteps ~= nil then
        p = M.problems(s.elseSteps, "else (step " .. i .. ")")
        if p then
          return p
        end
      end
    end
  end
  return nil
end

-- Run at ------------------------------------------------------------------------------------

-- A job that goes to a place or F3 coordinates and calls job there. opts: job, inputs,
-- place | world (+ facing), supply?, deposit? (place names), allowDig?, allowAttack? (the
-- called job's, which the caller must allow), decls? (the called job's input declarations:
-- its item inputs become the wrapper's own, passed through to the call).
function M.runAt(opts)
  local target
  if opts.place then
    target = { k = "goto", place = opts.place }
  else
    target = { k = "goto", world = copy(opts.world), facing = opts.facing }
  end
  local where = opts.place or (type(opts.world) == "table" and (opts.world.x .. "," .. opts.world.y .. "," .. opts.world.z)) or "?"
  -- Item inputs are declared on the wrapper and passed through, so a run can give them as
  -- turtle slots (slots resolve only on the job the turtle runs, never inside a call).
  local decls, call = nil, copy(opts.inputs or {})
  for name, d in pairs(type(opts.decls) == "table" and opts.decls or {}) do
    if type(name) == "string" and type(d) == "table" and d.type == "item" then
      decls = decls or {}
      decls[name] = { type = "item", allowed = copy(d.allowed), slot = d.slot }
      call[name] = { input = name }
    end
  end
  return {
    description = ("Run " .. tostring(opts.job) .. " at " .. where):sub(1, route_library.MAX_NOTE),
    inputs = decls,
    steps = { target, { k = "call", job = opts.job, inputs = call } },
    allowDig = opts.allowDig == true or nil,
    allowAttack = opts.allowAttack == true or nil,
    supply = opts.supply and { ["*"] = opts.supply } or nil,
    deposit = opts.deposit,
  }
end

-- Shown on the call form when the called program has a default slot.
function M.callNote()
  return "Item inputs need a name or pass-through ($name): slots resolve only on the top job."
end

-- The default library name for a job's "run at" wrapper.
function M.runAtName(job)
  local base = tostring(job):gsub("[^%w_%-]", "_")
  return base:sub(1, route_util.MAX_NAME - 3) .. "_at"
end

-- Record: a composed wait as the condition (and timeout) rec_wait takes.
function M.recWait(s)
  if s.what == "time" then
    return { k = "elapsed", secs = s.secs }, nil
  elseif s.what == "redstone" then
    return { k = "redstone", side = s.side, on = s.state }, nil
  end
  return copy(s.untilCond), s.timeout
end

-- Blueprint materials: { { item, count } } sorted by item.
function M.materials(bp)
  local counts, items = {}, {}
  for _, c in ipairs(type(bp) == "table" and type(bp.cells) == "table" and bp.cells or {}) do
    if type(c) == "table" and validItem(c.item) then
      if not counts[c.item] then
        items[#items + 1] = c.item
      end
      counts[c.item] = (counts[c.item] or 0) + 1
    end
  end
  table.sort(items)
  local out = {}
  for i, item in ipairs(items) do
    out[i] = { item = item, count = counts[item] }
  end
  return out
end

-- Names of the blueprints a step list builds (recursively).
function M.blueprintsIn(steps, out)
  out = out or {}
  for _, s in ipairs(type(steps) == "table" and steps or {}) do
    if type(s) == "table" then
      if s.k == "blueprint" and type(s.name) == "string" then
        out[s.name] = true
      end
      M.blueprintsIn(s.steps, out)
      M.blueprintsIn(s.elseSteps, out)
    end
  end
  return out
end

return M
