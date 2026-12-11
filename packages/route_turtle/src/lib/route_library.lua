-- Route turtle library: places, patterns and jobs on disk and validated job inputs (the
-- fuel estimate is route_fuel's). Job inputs come from other computers: they are untrusted and only fill
-- declared item/number fields, never places, patterns, step kinds or permissions.
-- An item input's `allowed` list is matched exactly: an entry "#c:crops" admits only the
-- input string "#c:crops", never an item name carrying that tag.
local route_pose = require("src.lib.route_pose")
local route_fuel = require("src.lib.route_fuel")
local route_call = require("src.lib.route_call")
local route_blueprint = require("src.lib.route_blueprint")
local route_cond = require("src.lib.route_cond")
local route_util = require("src.lib.route_util")
local route_shapes = require("src.lib.route_shapes")
local route_inputs = require("src.lib.route_inputs")
local state = require("turtle_lib.state")

local M = {}
M.VERSION = 1
M.DEFAULT_DIR = "route"
-- maxDepth: how deep repeat/if steps may nest, and conditions inside any/all/not.
M.DEFAULTS = { fuelMargin = 64, maxDepth = 4 }
-- Longest single wait and redstone pulse a step may ask for, in seconds.
M.MAX_WAIT_SECS = 3600
M.MAX_PULSE_SECS = 60
M.MAX_ROUNDS = 1000000
M.MAX_NOTE = 200
-- Most steps one job may resolve to, nested and called ones included: calls can fan out
-- (a job calling a job that calls ... several times each), and every resolved step costs
-- memory, validation time and fingerprint text.
M.MAX_RESOLVED_STEPS = 2000

local KINDS = { "places", "patterns", "jobs", "blueprints" }
local MOVE_OPS = { forward = true, back = true, up = true, down = true, turnLeft = false, turnRight = false }
local SIDES = route_util.SIDES
local DIRS = route_util.DIRS
M.DIRS = DIRS
M.MOVE_OPS = MOVE_OPS
-- Step and condition fields an input may fill, with the input type each needs.
local INPUT_FIELDS = { item = "item", amount = "int", secs = "int", atLeast = "int", atMost = "int", min = "int", timeout = "int",
  match = "item", forward = "int", right = "int", up = "int", maxBlocks = "int", maxDistance = "int" }
local COND_INPUT_FIELDS = { item = "item", atLeast = "int", atMost = "int", fillAtLeast = "int", fillAtMost = "int",
  below = "int", secs = "int" }
-- Step fields holding nested step lists or conditions: never inputs, resolved recursively.
local STEP_LISTS = { steps = true, elseSteps = true }
local COND_FIELDS = { cond = true, untilCond = true }
-- Step fields holding plain data tables (recipe grid, transfer source, item list): copied
-- as they are and checked by the step's own rule, never inputs.
-- A call's inputs are resolved by route_call, a goto's world goal by checkStep.
local DATA_FIELDS = { grid = true, from = true, items = true, world = true, inputs = true }
-- Steps that only work in jobs (they need the job state's step path).
local CONTROL = { ["repeat"] = true, ["if"] = true }

local copy = route_util.copy
local isInt = route_util.isInt
local validItem = route_util.validItem
local isList = route_util.isList

local function validPose(p)
  return type(p) == "table" and isInt(p.x) and isInt(p.y) and isInt(p.z) and isInt(p.f) and p.f >= 0 and p.f <= 3
end

local samePose = route_util.samePose

local function settings(cfg)
  local out = {}
  for k, v in pairs(M.DEFAULTS) do
    out[k] = v
  end
  for k, v in pairs(cfg or {}) do
    out[k] = v
  end
  return out
end

-- Library -----------------------------------------------------------------------------

local SHAPES = {
  places = validPose,
  patterns = function(e)
    return type(e) == "table" and type(e.place) == "string" and isList(e.steps)
  end,
  jobs = function(e)
    return type(e) == "table" and isList(e.steps) and (e.inputs == nil or type(e.inputs) == "table")
  end,
  blueprints = route_blueprint.valid,
}

-- kind is "places", "patterns", "jobs" or "blueprints". Malformed entries are dropped; a job that
-- needs one then fails validation by name.
function M.migrate(kind, data)
  if not SHAPES[kind] then
    return nil, "unknown library kind " .. tostring(kind)
  end
  if type(data) ~= "table" then
    return nil, "route " .. kind .. " data is not a table"
  end
  if data.v ~= M.VERSION then
    return nil, "unsupported route " .. kind .. " version " .. tostring(data.v)
  end
  if type(data[kind]) ~= "table" then
    return nil, "route " .. kind .. " data has no " .. kind .. " table"
  end
  local out = { v = M.VERSION, [kind] = {} }
  for name, entry in pairs(data[kind]) do
    if type(name) == "string" and SHAPES[kind](entry) then
      out[kind][name] = kind == "blueprints" and route_blueprint.copy(entry) or copy(entry)
    end
  end
  return out
end

function M.loadLibrary(dir)
  dir = dir or M.DEFAULT_DIR
  local lib = {}
  for _, kind in ipairs(KINDS) do
    local data, err = M.migrate(kind, state.load(dir .. "/" .. kind .. ".dat", { v = M.VERSION, [kind] = {} }))
    if not data then
      return nil, err
    end
    lib[kind] = data[kind]
  end
  return lib
end

function M.saveLibrary(dir, lib)
  dir = dir or M.DEFAULT_DIR
  for _, kind in ipairs(KINDS) do
    local ok, err = state.save(dir .. "/" .. kind .. ".dat", { v = M.VERSION, [kind] = (lib or {})[kind] or {} }, { stream = true })
    if not ok then
      return false, err
    end
  end
  return true
end

-- Validation ---------------------------------------------------------------------------

local function checkInput(name, decl, v)
  local derr = route_inputs.checkDecl(name, decl)
  if derr then
    return derr
  end
  if decl.type == "item" then
    if not validItem(v) then
      return "input " .. name .. " must be an item name or #tag"
    end
    if decl.allowed ~= nil then
      for _, a in ipairs(decl.allowed) do
        if a == v then
          return nil
        end
      end
      return "input " .. name .. " is not in the allowed list"
    end
    return nil
  elseif decl.type == "int" then
    if not isInt(v) then
      return "input " .. name .. " must be an integer"
    end
    if decl.min ~= nil and v < decl.min then
      return "input " .. name .. " is below " .. tostring(decl.min)
    end
    if decl.max ~= nil and v > decl.max then
      return "input " .. name .. " is above " .. tostring(decl.max)
    end
    return nil
  end
  return "input " .. name .. " has an unsupported type"
end

-- The validated value of an { input = name } field, or nil, err.
local function inputValue(field, v, fields, decls, values)
  local name, want = v.input, fields[field]
  if type(name) ~= "string" or not want then
    return nil, "field " .. tostring(field) .. " cannot take an input"
  end
  if type(decls[name]) ~= "table" or decls[name].type ~= want then
    return nil, "field " .. field .. " needs a declared " .. want .. " input"
  end
  return values[name]
end

-- Copy of a condition with input fields filled; structure is checked by route_cond.validate.
local function resolveCond(c, decls, values, depth, maxDepth)
  if type(c) ~= "table" then
    return nil, "condition is not a table"
  end
  if depth > maxDepth then
    return nil, "condition nested too deep (limit " .. maxDepth .. ")"
  end
  local out = {}
  for field, v in pairs(c) do
    local err
    if field == "conds" and isList(v) then
      out.conds = {}
      for i, sub in ipairs(v) do
        out.conds[i], err = resolveCond(sub, decls, values, depth + 1, maxDepth)
        if err then
          return nil, err
        end
      end
    elseif field == "cond" then
      out.cond, err = resolveCond(v, decls, values, depth + 1, maxDepth)
    elseif type(v) == "table" then
      out[field], err = inputValue(field, v, COND_INPUT_FIELDS, decls, values)
    else
      out[field] = v
    end
    if err then
      return nil, err
    end
  end
  return out
end

-- Copy of step with { input = name } fields replaced by validated values. Nested step
-- lists are left for checkSteps; conditions are resolved here.
local function resolveStep(step, decls, values, maxDepth)
  if type(step) ~= "table" then
    return nil, "step is not a table"
  end
  local out = {}
  for field, v in pairs(step) do
    local err
    if STEP_LISTS[field] then
      out[field] = v
    elseif COND_FIELDS[field] then
      out[field], err = resolveCond(v, decls, values, 1, maxDepth)
    elseif DATA_FIELDS[field] then
      out[field] = copy(v)
    elseif type(v) == "table" then
      out[field], err = inputValue(field, v, INPUT_FIELDS, decls, values)
    else
      out[field] = v
    end
    if err then
      return nil, err
    end
  end
  return out
end

-- goto { world, facing }: the dock-relative goal (s.goal) from the dock's recorded world
-- coordinates and compass; nil or an error.
local function worldGoal(s, dock)
  local goal, err = route_pose.worldToPose(dock, s.world)
  if not goal then
    return err
  end
  if s.facing ~= nil then
    goal.f = route_pose.compassToFacing(dock.compass, s.facing)
    if goal.f == nil then
      return "goto facing must be north, east, south or west"
    end
  end
  if s.place ~= nil then
    return "goto has either place or world"
  end
  s.goal = goal
  return nil
end

local function optItem(v)
  return v == nil or validItem(v)
end

local function secsUpTo(v, max)
  return type(v) == "number" and v >= 0 and v <= max
end

local SLOTS = route_util.SLOTS
local IS_GRID = route_util.IS_GRID
-- Most crafts, items moved or listed in one step.
M.MAX_STACK = 64
M.MAX_ITEM_LIST = 16

local function slotNo(v)
  return isInt(v) and v >= 1 and v <= SLOTS
end

local function plainItem(v)
  return validItem(v) and v:sub(1, 1) ~= "#"
end

-- A recipe: item names (no tags) in grid slots 1,2,3,5,6,7,9,10,11, at least one.
local function validGrid(grid)
  if type(grid) ~= "table" or next(grid) == nil then
    return false
  end
  for slot, item in pairs(grid) do
    if not (isInt(slot) and IS_GRID[slot] and plainItem(item)) then
      return false
    end
  end
  return true
end

local function validItemList(items)
  if not isList(items) or #items == 0 or #items > M.MAX_ITEM_LIST then
    return false
  end
  for _, item in ipairs(items) do
    if not validItem(item) then
      return false
    end
  end
  return true
end

-- A transfer source: a slot, or { item = name } for the stacks holding that item.
local function validSource(from)
  if type(from) == "table" then
    return next(from) == "item" and next(from, "item") == nil and validItem(from.item)
  end
  return slotNo(from)
end

local CHECKS = {
  craft = function(s)
    return isInt(s.count) and s.count >= 1 and s.count <= M.MAX_STACK and validGrid(s.grid)
  end,
  select = function(s)
    return (s.slot ~= nil) ~= (s.item ~= nil) and (s.slot == nil or slotNo(s.slot)) and optItem(s.item)
  end,
  transfer = function(s)
    return validSource(s.from) and slotNo(s.to) and s.from ~= s.to
      and (s.count == "all" or (isInt(s.count) and s.count >= 1 and s.count <= M.MAX_STACK))
  end,
  keepFree = function(s)
    return slotNo(s.slots) and DIRS[s.dir] ~= nil
  end,
  dumpExcept = function(s)
    return validItemList(s.items) and DIRS[s.dir] ~= nil and (s.dropFuel == nil or type(s.dropFuel) == "boolean")
  end,
  move = function(s)
    return MOVE_OPS[s.op] ~= nil
  end,
  take = function(s)
    return DIRS[s.dir] and (s.amount == "all" or (isInt(s.amount) and s.amount > 0)) and optItem(s.item)
  end,
  redstone = function(s)
    return SIDES[s.side] and (s.mode == "on" or s.mode == "off" or (s.mode == "pulse" and secsUpTo(s.secs, M.MAX_PULSE_SECS)))
  end,
  wait = function(s)
    if s.what == "time" then
      return secsUpTo(s.secs, M.MAX_WAIT_SECS)
    elseif s.what == "redstone" then
      return SIDES[s.side] and type(s.state) == "boolean"
    elseif s.what == "block" then
      return DIRS[s.dir] and type(s.present) == "boolean" and optItem(s.name)
    elseif s.what == "inventory" then
      return DIRS[s.dir] and optItem(s.item) and (s.atLeast ~= nil or s.atMost ~= nil)
        and (s.atLeast == nil or isInt(s.atLeast)) and (s.atMost == nil or isInt(s.atMost))
    end
    return false
  end,
  dig = function(s)
    return DIRS[s.dir] and optItem(s.item)
  end,
  equip = function(s)
    return (s.side == "left" or s.side == "right") and validItem(s.item)
  end,
  refuel = function(s)
    return isInt(s.min) and s.min >= 0
  end,
}
CHECKS.drop = CHECKS.take
CHECKS.place = CHECKS.dig
CHECKS.attack = CHECKS.dig
CHECKS.use = CHECKS.dig

local checkSteps

-- nil or an error for a condition. snaps: an enclosing wait/loop snapshot exists.
local function checkCond(c, cx, snaps)
  local ok, err = route_cond.validate(c, 1, cx.maxDepth)
  if not ok then
    return err
  end
  if not snaps and next(route_cond.snapDirs(c)) then
    return "appeared/changed need an enclosing wait or repeat"
  end
  return nil
end

-- The check context one nesting level deeper.
local function childCx(cx)
  local sub = {}
  for k, v in pairs(cx) do
    sub[k] = v
  end
  sub.depth = cx.depth + 1
  return sub
end

-- Checks a nested step list one level deeper; returns the resolved list or nil, err.
local function checkBody(lib, job, steps, cx, inLoop)
  if cx.depth + 1 > cx.maxDepth then
    return nil, "steps nested too deep (limit " .. cx.maxDepth .. ")"
  end
  local out = {}
  local sub = childCx(cx)
  sub.inLoop = cx.inLoop or inLoop
  local err = checkSteps(lib, job, steps, sub, out)
  if err then
    return nil, err
  end
  return out
end

-- Control-flow, condition-wait and note steps: nil or an error; nested lists in s are
-- replaced by their resolved copies.
local function checkControl(lib, job, s, cx)
  local k, err = s.k, nil
  if k == "note" then
    if type(s.text) ~= "string" or #s.text == 0 or #s.text > M.MAX_NOTE then
      return "note needs a text of 1 to " .. M.MAX_NOTE .. " characters"
    end
  elseif k == "wait" then
    if s.what ~= nil then
      return "wait has either what or untilCond"
    end
    if s.timeout ~= nil and not secsUpTo(s.timeout, M.MAX_WAIT_SECS) then
      return "wait timeout must be 0 to " .. M.MAX_WAIT_SECS .. " s"
    end
    return checkCond(s.untilCond, cx, true)
  elseif k == "repeat" then
    if s.untilCond == nil and s.maxRounds == nil then
      return "repeat needs untilCond or maxRounds"
    end
    if s.elseSteps ~= nil then
      return "repeat has no elseSteps (only if has)"
    end
    if s.maxRounds ~= nil and not (isInt(s.maxRounds) and s.maxRounds >= 1 and s.maxRounds <= M.MAX_ROUNDS) then
      return "maxRounds must be 1 to " .. M.MAX_ROUNDS
    end
    err = s.untilCond ~= nil and checkCond(s.untilCond, cx, true)
    if err then
      return err
    end
    s.steps, err = checkBody(lib, job, s.steps, cx, true)
  elseif k == "if" then
    err = checkCond(s.cond, cx, cx.inLoop)
    if err then
      return err
    end
    s.steps, err = checkBody(lib, job, s.steps, cx)
    if not err and s.elseSteps ~= nil then
      s.elseSteps, err = checkBody(lib, job, s.elseSteps, cx)
    end
  end
  return err
end

-- Returns nil or an error for one resolved step.
local function checkStep(lib, job, s, cx)
  local k, inPattern = s.k, cx.inPattern
  if s.goal ~= nil or s.bp ~= nil then
    return "goal and bp are filled in by validation, never given"
  elseif (route_shapes.KINDS[k] or k == "call") and inPattern then
    return k .. " is not allowed inside a pattern"
  elseif k == "call" then
    return route_call.check(lib, job, s, cx, { checkSteps = checkSteps, checkInput = checkInput, childCx = childCx })
  elseif k == "blueprint" then
    -- The blueprint itself goes into the resolved step: the fingerprint covers it.
    local bp = type(s.name) == "string" and (lib.blueprints or {})[s.name]
    if not route_blueprint.valid(bp) then
      return "missing blueprint " .. tostring(s.name)
    end
    s.bp = copy(bp)
    return route_shapes.check(s, job)
  elseif route_shapes.KINDS[k] then
    return route_shapes.check(s, job)
  elseif k == "goto" and s.world ~= nil and not inPattern then
    return worldGoal(s, cx.dock)
  elseif (k == "goto" or k == "pattern") and inPattern then
    return k .. " is not allowed inside a pattern"
  elseif CONTROL[k] or (k == "wait" and s.untilCond ~= nil) then
    if inPattern then
      return k .. " is not allowed inside a pattern"
    end
    return checkControl(lib, job, s, cx)
  elseif k == "note" then
    return checkControl(lib, job, s, cx)
  elseif k == "goto" or (k == "refuel" and s.place ~= nil) then
    if type(s.place) ~= "string" or not validPose(lib.places[s.place]) then
      return "missing place " .. tostring(s.place)
    end
  elseif k == "pattern" then
    local pat = type(s.name) == "string" and lib.patterns[s.name]
    if not pat then
      return "missing pattern " .. tostring(s.name)
    end
    if not validPose(lib.places[pat.place]) then
      return "pattern " .. s.name .. " has missing place " .. tostring(pat.place)
    end
    local err = checkSteps(lib, job, pat.steps, { decls = {}, values = {}, inPattern = true, maxDepth = cx.maxDepth, depth = 0 })
    return err and ("pattern " .. s.name .. ": " .. err)
  end
  if k == "dig" and job.allowDig ~= true then
    return "dig needs allowDig"
  elseif k == "attack" and job.allowAttack ~= true then
    return "attack needs allowAttack"
  end
  if k ~= "goto" and k ~= "pattern" and not (CHECKS[k] and CHECKS[k](s)) then
    return "bad " .. tostring(k) .. " step"
  end
  return nil
end

-- Returns nil or an error; fills out (if given) with resolved steps.
-- cx: { decls, values, maxDepth, depth (enclosing control steps), inLoop, inPattern }.
function checkSteps(lib, job, steps, cx, out)
  if not isList(steps) or #steps == 0 then
    return "no steps"
  end
  for i, step in ipairs(steps) do
    if cx.budget then
      cx.budget.n = cx.budget.n + 1
      if cx.budget.n > M.MAX_RESOLVED_STEPS then
        return "job resolves to more than " .. M.MAX_RESOLVED_STEPS .. " steps (calls fan out too far)"
      end
    end
    local s, err = resolveStep(step, cx.decls, cx.values, cx.maxDepth)
    err = err or checkStep(lib, job, s, cx)
    if err then
      return "step " .. i .. ": " .. err
    end
    if out then
      out[i] = s
    end
  end
  return nil
end

-- Canonical text of a value: sorted keys, so equal tables always give equal text.
local function canon(v)
  if type(v) ~= "table" then
    return type(v) == "string" and string.format("%q", v) or tostring(v)
  end
  local keys = {}
  for k in pairs(v) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return canon(a) < canon(b)
  end)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = "[" .. canon(k) .. "]=" .. canon(v[k])
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- Short fingerprint of a canonical text: a 32-bit djb2 hash, kept exact in doubles (h * 33
-- plus a byte stays below 2^38 before the mod), and the text's length. Job state stores
-- this instead of the text (a blueprint job's canon is hundreds of KB).
M.FINGERPRINT_PREFIX = "djb2:"
function M.hashText(text)
  local h = 5381
  for i = 1, #text, 64 do
    local bytes = { text:byte(i, i + 63) }
    for j = 1, #bytes do
      h = (h * 33 + bytes[j]) % 4294967296
    end
  end
  return string.format("%s%.0f:%d", M.FINGERPRINT_PREFIX, h, #text)
end

-- A saved fingerprint in today's form: job state written before the hash held the whole
-- canonical text, which hashes to the same value.
function M.migrateFingerprint(fp)
  if type(fp) == "string" and fp:sub(1, #M.FINGERPRINT_PREFIX) ~= M.FINGERPRINT_PREFIX then
    return M.hashText(fp)
  end
  return fp
end

-- Fingerprint of what a saved job's step indices refer to: resolved steps (with called
-- jobs, blueprints and world goals in them), the patterns they run, the permissions and
-- the trip settings. Resume refuses when it changed.
local function fingerprint(lib, job, steps)
  local patterns = {}
  local function collect(list)
    for _, s in ipairs(list or {}) do
      if s.k == "pattern" then
        patterns[s.name] = lib.patterns[s.name]
      end
      collect(s.steps) -- repeat, if and call bodies (a call's are the called job's steps)
      collect(s.k == "if" and s.elseSteps)
    end
  end
  collect(steps)
  return M.hashText(canon({ steps = steps, patterns = patterns, allowDig = job.allowDig == true,
    allowAttack = job.allowAttack == true, supply = job.supply, deposit = job.deposit, keepFree = job.keepFree }))
end

-- nil, or an error for the job's own settings: description, and the supply/deposit trip
-- settings (chosen by the player, never inputs): supply = { [item | "#tag" | "*"] =
-- place }, deposit = place, keepFree = slots a supply trip leaves empty.
local function checkSettings(lib, job)
  if job.description ~= nil and (type(job.description) ~= "string" or #job.description > M.MAX_NOTE) then
    return "description must be text of at most " .. M.MAX_NOTE .. " characters"
  end
  if job.supply ~= nil then
    if type(job.supply) ~= "table" then
      return "supply must map items to places"
    end
    for item, place in pairs(job.supply) do
      if not (item == "*" or validItem(item)) then
        return "supply key " .. tostring(item) .. " is not an item, #tag or *"
      elseif type(place) ~= "string" or not validPose(lib.places[place]) then
        return "missing supply place " .. tostring(place)
      end
    end
  end
  if job.deposit ~= nil and (type(job.deposit) ~= "string" or not validPose(lib.places[job.deposit])) then
    return "missing deposit place " .. tostring(job.deposit)
  end
  if job.keepFree ~= nil and not (isInt(job.keepFree) and job.keepFree >= 0 and job.keepFree < SLOTS) then
    return "keepFree must be 0 to " .. (SLOTS - 1)
  end
  return nil
end

-- dock: the turtle's dock record (route_pose), needed by goto { world }.
local function prepare(lib, jobName, values, cfg, dock)
  if type(lib) ~= "table" or type(lib.jobs) ~= "table" or type(lib.places) ~= "table" or type(lib.patterns) ~= "table" then
    return nil, "no library"
  end
  local job = type(jobName) == "string" and lib.jobs[jobName]
  if type(job) ~= "table" then
    return nil, "unknown job " .. tostring(jobName)
  end
  if values == nil then
    values = {}
  end
  if type(values) ~= "table" then
    return nil, "inputs must be a table"
  end
  local decls = type(job.inputs) == "table" and job.inputs or {}
  for name in pairs(values) do
    if type(name) ~= "string" or decls[name] == nil then
      return nil, "unknown input " .. tostring(name)
    end
  end
  local inputs = {}
  for name, decl in pairs(decls) do
    local err = route_inputs.checkDecl(name, decl)
    if err then
      return nil, err
    end
    if values[name] == nil then
      return nil, "missing input " .. tostring(name)
    end
    err = checkInput(name, decl, values[name])
    if err then
      return nil, err
    end
    inputs[name] = values[name]
  end
  local steps = {}
  local maxDepth = settings(cfg).maxDepth
  if not isInt(maxDepth) or maxDepth < 1 then
    return nil, "bad maxDepth setting"
  end
  local err = checkSettings(lib, job) or checkSteps(lib, job, job.steps, { decls = decls, values = inputs,
    maxDepth = maxDepth, depth = 0, calls = { jobName }, dock = dock, budget = { n = 0 } }, steps)
  if err then
    return nil, err
  end
  return { job = job, inputs = inputs, steps = steps, fingerprint = fingerprint(lib, job, steps),
    stationary = M.isStationary({ steps = steps }) }
end

-- Resolved inputs, or nil, err. Nothing runs on a rejected job. dock: as for prepare.
function M.validate(lib, jobName, values, cfg, dock)
  local p, err = prepare(lib, jobName, values, cfg, dock)
  if not p then
    return nil, err
  end
  return p.inputs
end

-- True when the job (recursively) never moves the turtle: no goto, pattern, move, shape,
-- blueprint or refuel at a place. Such a job runs where the turtle stands, without a dock
-- or pose. Pass resolved steps ({ steps = p.steps }) so called jobs are looked into.
function M.isStationary(job)
  local function still(list)
    if type(list) ~= "table" then
      return true
    end
    for _, s in ipairs(list) do
      if type(s) ~= "table" or s.k == "goto" or s.k == "pattern" or s.k == "move" or route_shapes.KINDS[s.k]
        or (s.k == "refuel" and s.place ~= nil) then
        return false
      end
      if not (still(s.steps) and still(s.elseSteps)) then
        return false
      end
    end
    return true
  end
  return type(job) == "table" and still(job.steps)
end

M.resolveSlots = route_inputs.resolveSlots
M.copy = copy
M.isInt = isInt
M.validPose = validPose
M.prepare = prepare
M.remainingMoves = route_fuel.remainingMoves
M.remainingMovesAt = route_fuel.remainingMovesAt

return M
