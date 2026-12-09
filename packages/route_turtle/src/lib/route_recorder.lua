-- Route turtle recorder: the rec_* commands a paired pocket sends to teach the turtle by
-- demonstration. The service runs them one at a time in its worker and acks the returned
-- table (a refusal carries err). Recording lives in RAM: a reboot ends it, and what was
-- saved before (places, patterns, jobs, blueprints) is on disk.
--
-- The stretch: steps recorded since the last marked place. rec_end_pattern saves it as a
-- pattern anchored at that place, or, when it holds logic blocks (repeat, if, wait until),
-- as a position-independent job ("goto <place>" plus "call" runs it there). Blocks may
-- hold moves (job-level move steps): "repeat with a shift" is a marked round whose body
-- ends with the move to the next round's start (rec_wrap_repeat { shift = op }, or the
-- round's own trailing move).
-- Item actions run as a one-step job through route_job, so they are validated (the same
-- checks as route_library), logged and executed exactly as in a job. Shape actions (digBox,
-- buildBox, followVein) run the same way and move the turtle; patterns cannot hold shapes,
-- so a stretch with one is saved as a position-independent job. A craft without a grid is
-- recorded from the recipe arranged in the turtle's grid slots, checked with craft(0).
local route_job = require("src.lib.route_job")
local route_library = require("src.lib.route_library")
local route_libstore = require("src.lib.route_libstore")
local route_pose = require("src.lib.route_pose")
local route_cond = require("src.lib.route_cond")
local route_blueprint = require("src.lib.route_blueprint")
local route_steps = require("src.lib.route_steps")
local route_util = require("src.lib.route_util")

local M = {}
M.ACTION_FILE = "state/route/rec_action.dat"
-- Job name used only inside a temporary copy of the library, never saved.
M.ACTION_JOB = "_rec_action"
-- Most steps one stretch holds, and the most observed slots and tags an ack carries.
M.MAX_STEPS = 500
M.MAX_OBS_SLOTS = 32
M.MAX_OBS_TAGS = 16
M.MAX_OBS_STATE = 16

local MOVES = { forward = true, back = true, up = true, down = true, turnLeft = true, turnRight = true }
local INVERSE = { forward = "back", back = "forward", up = "down", down = "up", turnLeft = "turnRight", turnRight = "turnLeft" }
-- Step kinds a pocket may run as a recorded action (waits are recorded with rec_wait).
local ACTIONS = { take = true, drop = true, redstone = true, dig = true, place = true, attack = true, equip = true,
  refuel = true, craft = true, select = true, transfer = true, keepFree = true, dumpExcept = true, use = true, note = true,
  digBox = true, buildBox = true, followVein = true }
local SHAPES = { digBox = true, buildBox = true, followVein = true }
local DIRS = route_util.DIRS
local AIR = route_cond.AIR
local copy = route_util.copy
local isInt = route_util.isInt
local samePose = route_util.samePose

local function err(reason, extra)
  local d = extra or {}
  d.err = reason
  return d
end

local Recorder = {}
Recorder.__index = Recorder

-- deps: pose, map, turtle, peripheral, lib, libDir, cfg, jobCtx() (a route_job ctx without
-- lib and jobFile), saveMap(force), moved() (a recorded move happened), actionFile?
function M.new(deps)
  return setmetatable({ deps = deps, rec = nil }, Recorder)
end

function Recorder:active()
  return self.rec ~= nil
end

function Recorder:poseNow()
  local pose = self.deps.pose
  return pose:known() and pose:get() or nil
end

local function blockName(t, fn)
  local ok, info = t[fn]()
  if ok and type(info) == "table" and type(info.name) == "string" then
    return info.name, info
  end
  return "air", nil
end

function Recorder:inspectAll()
  local t = self.deps.turtle
  return { front = blockName(t, "inspect"), up = blockName(t, "inspectUp"), down = blockName(t, "inspectDown") }
end

-- Moves and pose result for an ack.
function Recorder:moveAck(extra)
  extra = extra or {}
  extra.pose = self:poseNow()
  extra.inspect = self:inspectAll()
  extra.steps = self.rec and #self.rec.steps or 0
  return extra
end

-- Stores a library entry (checked and saved by route_libstore): nil or an err table.
function Recorder:store(kind, name, entry)
  local d = self.deps
  local ok, why, detail = route_libstore.put(d.lib, d.libDir or route_library.DEFAULT_DIR, kind, name, entry, d.cfg,
    d.pose:dock())
  if not ok then
    return err(why, { detail = detail ~= nil and tostring(detail) or nil })
  end
  return nil
end

-- Journals one move or turn; true, or false, reason.
function Recorder:move(op)
  local pose = self.deps.pose
  local ok, why = pose[op](pose)
  if not ok then
    return false, why or "blocked"
  end
  self.deps.moved()
  return true
end

-- Runs one action step as a stationary one-step job.
function Recorder:runAction(s)
  local lib = self.deps.lib
  local tmp = { places = lib.places, patterns = lib.patterns, blueprints = lib.blueprints,
    jobs = { [M.ACTION_JOB] = { steps = { s }, allowDig = true, allowAttack = true } } }
  local ctx = self.deps.jobCtx()
  ctx.lib, ctx.jobFile = tmp, self.deps.actionFile or M.ACTION_FILE
  ctx.noDivert = true -- fails where it stands: the recording stays in step with the pose
  route_job.cancel(ctx)
  local ok, f = route_job.run(ctx, M.ACTION_JOB, {}, { id = "recording" })
  route_job.cancel(ctx) -- a resumable failure keeps no state behind
  return ok, f
end

-- The recipe arranged in the turtle's grid slots: { [slot] = item name }, or nil, reason.
-- Checked with craft(0) (validates without crafting); a bare craft() is never called.
function Recorder:gridNow()
  local t = self.deps.turtle
  if type(t.craft) ~= "function" then
    return nil, "not_crafting_turtle"
  end
  local grid = {}
  for _, slot in ipairs(route_util.GRID_SLOTS) do
    local d = t.getItemDetail(slot)
    if d and type(d.name) == "string" then
      grid[slot] = d.name
    end
  end
  if next(grid) == nil then
    return nil, "empty_grid"
  end
  local ok = t.craft(0)
  if not ok then
    return nil, "bad_recipe"
  end
  return grid
end

-- The cell a dir faces from pose p (dock axes).
local function targetCell(p, dir)
  if dir == "up" then
    return { x = p.x, y = p.y + 1, z = p.z }
  elseif dir == "down" then
    return { x = p.x, y = p.y - 1, z = p.z }
  end
  local n = route_pose.nextPose(p, "forward")
  return { x = n.x, y = n.y, z = n.z }
end

-- Offset of cell from the blueprint start, in the start pose's axes (facing 0 = forward).
local function bpOffset(start, cell)
  local d = route_pose.worldToDock(route_pose.COMPASS[start.f + 1], cell.x - start.x, cell.y - start.y, cell.z - start.z)
  return { dx = d.x, dy = d.y, dz = d.z }
end

-- Name of the item one placement used: the step's plain item, else what one fewer of.
local function placedItem(s, before, after)
  if type(s.item) == "string" and s.item:sub(1, 1) ~= "#" then
    return s.item
  end
  for name, n in pairs(before) do
    if (after[name] or 0) == n - 1 then
      return name
    end
  end
  return nil
end

-- Records a blueprint placement (or removal); returns the number of entries added.
function Recorder:notePlacement(s, cell, before)
  local bp = self.rec.bp
  if #bp.placements >= route_blueprint.MAX_CELLS then
    return 0
  end
  local p = bpOffset(bp.start, cell)
  if s.k == "dig" then
    p.removed = true
  else
    p.item = placedItem(s, before, route_steps.countByName(self.deps.turtle))
    if not p.item then
      return 0
    end
  end
  bp.placements[#bp.placements + 1] = p
  return 1
end

function Recorder:push(entry)
  local steps = self.rec.steps
  steps[#steps + 1] = entry
end

-- Plain steps of entries, and whether they hold moves, logic blocks, digs and attacks.
local function strip(entries)
  local out, info = {}, {}
  for i, e in ipairs(entries) do
    out[i] = copy(e.s)
    info.moves = info.moves or e.kind == "move"
    info.blocks = info.blocks or e.kind == "block" or e.shape == true
    info.dig = info.dig or e.dig
    info.attack = info.attack or e.attack
  end
  return out, info
end

-- Moves that lead back to the stretch start: the recorded moves reversed and inverted,
-- with moves that cancel out (forward then back, left then right) dropped first.
local function returnPlan(entries)
  local stack = {}
  for _, e in ipairs(entries) do
    if e.kind == "move" then
      local op = e.s.op
      if #stack > 0 and stack[#stack] == INVERSE[op] then
        stack[#stack] = nil
      else
        stack[#stack + 1] = op
      end
    end
  end
  local plan = {}
  for i = #stack, 1, -1 do
    plan[#plan + 1] = INVERSE[stack[i]]
  end
  return plan
end

-- Entries since the mark, checked for wrapping.
function Recorder:stretch()
  local rec = self.rec
  if not rec.mark then
    return nil, "no_mark"
  end
  local inner = {}
  for i = rec.mark, #rec.steps do
    inner[#inner + 1] = rec.steps[i]
  end
  if #inner == 0 then
    return nil, "empty_stretch"
  end
  return inner
end

-- Replaces the stretch since the mark by one block entry.
function Recorder:wrap(inner, s)
  local rec = self.rec
  for i = #rec.steps, rec.mark, -1 do
    rec.steps[i] = nil
  end
  local _, info = strip(inner)
  self:push({ kind = "block", s = s, inner = inner, dig = info.dig, attack = info.attack })
  rec.mark = nil
  return { wrapped = s.k, steps = #inner }
end

function Recorder:checkCond(c)
  local ok, why = route_cond.validate(c, 1, (self.deps.cfg or {}).maxDepth or route_library.DEFAULTS.maxDepth)
  if not ok then
    return nil, why
  end
  return true
end

local H = {}

function H.rec_start(self)
  if not self.deps.pose:known() then
    return err("unknown_pose")
  end
  if not self.rec then
    self.rec = { steps = {}, place = nil, mark = nil, bp = nil }
  end
  return { recording = true, pose = self:poseNow(), place = self.rec.place, steps = #self.rec.steps }
end

function H.rec_move(self, msg)
  if not MOVES[msg.op] then
    return err("bad_op")
  end
  if not self.deps.pose:known() then
    return err("unknown_pose")
  end
  if #self.rec.steps >= M.MAX_STEPS then
    return err("recording_full")
  end
  local ok, why = self:move(msg.op)
  if not ok then
    return err(tostring(why), self:moveAck())
  end
  self:push({ kind = "move", s = { k = "move", op = msg.op } })
  return self:moveAck()
end

function H.rec_action(self, msg)
  local s = msg.step
  if type(s) ~= "table" or not ACTIONS[s.k] or (s.k == "refuel" and s.place ~= nil) then
    return err("bad_action")
  end
  if #self.rec.steps >= M.MAX_STEPS then
    return err("recording_full")
  end
  s = copy(s)
  s.goal, s.bp = nil, nil
  local t = self.deps.turtle
  if (s.k == "place" or s.k == "use") and s.item == nil then
    -- Recorded with the item it used, so a replay does not depend on the selected slot.
    local d = t.getItemDetail(t.getSelectedSlot())
    s.item = d and d.name or nil
  end
  if s.k == "craft" and s.grid == nil then
    local grid, why = self:gridNow()
    if not grid then
      return err(why)
    end
    s.grid = grid
  end
  local bp, p = self.rec.bp, self:poseNow()
  local cell = bp and p and (s.k == "place" or s.k == "dig") and DIRS[s.dir] and targetCell(p, s.dir)
  local before = cell and route_steps.countByName(t)
  local ok, f = self:runAction(s)
  if not ok then
    return err(tostring(f.reason or "failed"), { detail = f.detail ~= nil and tostring(f.detail) or nil,
      block = type(f.block) == "string" and f.block or nil })
  end
  local entry = { kind = "action", s = s, dig = s.k == "dig" or s.k == "digBox" or s.k == "followVein",
    attack = s.k == "attack", shape = SHAPES[s.k] or nil }
  if cell then
    entry.bp, entry.bpRef = self:notePlacement(s, cell, before), bp
  end
  self:push(entry)
  return { done = true, step = s, pose = self:poseNow(), steps = #self.rec.steps }
end

function H.rec_undo(self)
  local rec = self.rec
  local e = rec.steps[#rec.steps]
  if not e then
    return err("nothing_to_undo")
  end
  local out
  if e.kind == "move" then
    local ok, why = self:move(INVERSE[e.s.op])
    if not ok then
      return err("undo_blocked", self:moveAck({ reason = tostring(why) }))
    end
    rec.steps[#rec.steps] = nil
    out = self:moveAck({ undone = "move", op = e.s.op })
  elseif e.kind == "action" then
    rec.steps[#rec.steps] = nil
    if e.bp and e.bpRef == rec.bp then
      for _ = 1, e.bp do
        rec.bp.placements[#rec.bp.placements] = nil
      end
    end
    out = { undone = "action", step = e.s, worldUnchanged = true,
      note = "removed from the recording only; the item action was not reversed" }
  else
    rec.steps[#rec.steps] = nil
    for _, inner in ipairs(e.inner or {}) do
      self:push(inner)
    end
    out = { undone = e.s.k, unwrapped = e.inner and #e.inner or 0 }
  end
  if rec.mark and rec.mark > #rec.steps + 1 then
    rec.mark = nil
  end
  out.steps = #rec.steps
  return out
end

function H.rec_mark_place(self, msg)
  if not route_util.validName(msg.name) then
    return err("bad_name")
  end
  local p = self:poseNow()
  if not p then
    return err("unknown_pose")
  end
  local refused = self:store("places", msg.name, p)
  if refused then
    return refused
  end
  local rec = self.rec
  local discarded = #rec.steps
  rec.place, rec.steps, rec.mark = msg.name, {}, nil
  self.deps.saveMap(true)
  return { place = msg.name, pose = p, discarded = discarded }
end

-- Drives the return (returnPlan) to the stretch start, recording each move. true, or an err table.
function Recorder:returnToStart(plan)
  for i, op in ipairs(plan) do
    local ok, why = self:move(op)
    if not ok then
      return err("return_blocked", self:moveAck({ reason = tostring(why), done = i - 1 }))
    end
    self:push({ kind = "move", s = { k = "move", op = op } })
  end
  return true
end

function H.rec_end_pattern(self, msg)
  local rec, lib = self.rec, self.deps.lib
  if not route_util.validName(msg.name) then
    return err("bad_name")
  end
  if not rec.place then
    return err("no_place")
  end
  local at = lib.places[rec.place]
  if not at then
    return err("no_place")
  end
  if #rec.steps == 0 then
    return err("nothing_recorded")
  end
  local steps, info = strip(rec.steps)
  local kind, entry, returned = "patterns", { place = rec.place, steps = steps }, 0
  if info.blocks then
    -- Logic blocks make a position-independent job: it runs where it starts ("goto place"
    -- plus "call" runs it there), so it need not end at the place.
    kind, entry = "jobs", { steps = steps, allowDig = info.dig or nil, allowAttack = info.attack or nil,
      description = "recorded at " .. rec.place }
  elseif not samePose(self:poseNow(), at) then
    local plan = returnPlan(rec.steps)
    if msg.returnFirst ~= true then
      return err("not_at_place", { offerReturn = true, place = rec.place, moves = #plan })
    end
    -- Check the pattern with its return before driving, so a refusal records no moves.
    for _, op in ipairs(plan) do
      steps[#steps + 1] = { k = "move", op = op }
    end
    local ok, why = route_libstore.checkEntry(lib, kind, msg.name, entry, self.deps.cfg, self.deps.pose:dock())
    if not ok then
      return err("rejected", { detail = tostring(why) })
    end
    local before = #rec.steps
    local back = self:returnToStart(plan)
    if back ~= true then
      return back
    end
    returned = #rec.steps - before
    if not samePose(self:poseNow(), at) then
      return err("not_at_place", { place = rec.place })
    end
  end
  local refused = self:store(kind, msg.name, entry)
  if refused then
    return refused
  end
  rec.steps, rec.mark = {}, nil
  self.deps.saveMap(true)
  return { saved = kind == "patterns" and "pattern" or "job", name = msg.name, steps = #steps, returned = returned,
    place = rec.place }
end

-- Sorted list of up to n tag names from CC's { [tag] = true } shape or a plain array.
local function tagList(tags, n)
  local out = {}
  if type(tags) == "table" then
    for k, v in pairs(tags) do
      local name = (type(k) == "string" and v == true and k) or (type(v) == "string" and v) or nil
      if name then
        out[#out + 1] = name
      end
    end
  end
  table.sort(out)
  for i = #out, n + 1, -1 do
    out[i] = nil
  end
  return out
end

-- A block state with scalar values only, at most M.MAX_OBS_STATE keys.
local function plainState(st)
  if type(st) ~= "table" then
    return nil
  end
  local out, n = {}, 0
  for k, v in pairs(st) do
    local vt = type(v)
    if type(k) == "string" and (vt == "string" or vt == "number" or vt == "boolean") and n < M.MAX_OBS_STATE then
      out[k], n = v, n + 1
    end
  end
  return out
end

function H.rec_observe(self, msg)
  local d = DIRS[msg.dir]
  if not d then
    return err("bad_dir")
  end
  local per = self.deps.peripheral
  local inv = type(per) == "table" and type(per.wrap) == "function" and per.wrap(d.side) or nil
  local obs
  if type(inv) == "table" and type(inv.list) == "function" then
    local list, keys, slots = inv.list() or {}, {}, {}
    for slot in pairs(list) do
      if isInt(slot) then
        keys[#keys + 1] = slot
      end
    end
    table.sort(keys)
    for _, slot in ipairs(keys) do
      local st = list[slot]
      if type(st) == "table" and #slots < M.MAX_OBS_SLOTS then
        slots[#slots + 1] = { name = st.name, count = st.count }
      end
    end
    obs = { kind = "inv", dir = msg.dir, slots = slots, size = type(inv.size) == "function" and inv.size() or nil }
  else
    local name, info = blockName(self.deps.turtle, d.inspect)
    obs = { kind = "block", dir = msg.dir, name = info and name or AIR, state = info and plainState(info.state) or nil,
      tags = tagList(info and info.tags, M.MAX_OBS_TAGS) }
  end
  return { observation = obs, suggestions = route_cond.suggest(obs) }
end

function H.rec_mark_start(self)
  self.rec.mark = #self.rec.steps + 1
  return { mark = self.rec.mark }
end

function H.rec_wrap_repeat(self, msg)
  local inner, why = self:stretch()
  if not inner then
    return err(why)
  end
  if msg.maxRounds == nil and msg.untilCond == nil then
    return err("needs_stop_rule")
  end
  if msg.maxRounds ~= nil and not (isInt(msg.maxRounds) and msg.maxRounds >= 1 and msg.maxRounds <= route_library.MAX_ROUNDS) then
    return err("bad_rounds")
  end
  if msg.untilCond ~= nil then
    local ok, cerr = self:checkCond(msg.untilCond)
    if not ok then
      return err("bad_cond", { detail = tostring(cerr) })
    end
  end
  if msg.shift ~= nil then
    -- Repeat with a shift: the turtle makes the shift now, so it stands where round 2 starts.
    if not MOVES[msg.shift] then
      return err("bad_shift")
    end
    local ok, mwhy = self:move(msg.shift)
    if not ok then
      return err("shift_blocked", self:moveAck({ reason = tostring(mwhy) }))
    end
    self:push({ kind = "move", s = { k = "move", op = msg.shift } })
    inner = self:stretch()
  end
  local out = self:wrap(inner, { k = "repeat", steps = (strip(inner)), maxRounds = msg.maxRounds,
    untilCond = copy(msg.untilCond) })
  out.shift = msg.shift
  out.pose = self:poseNow()
  return out
end

function H.rec_wrap_if(self, msg)
  local inner, why = self:stretch()
  if not inner then
    return err(why)
  end
  if msg.negate ~= nil and type(msg.negate) ~= "boolean" then
    return err("bad_negate")
  end
  local ok, cerr = self:checkCond(msg.cond)
  if not ok then
    return err("bad_cond", { detail = tostring(cerr) })
  end
  local cond = copy(msg.cond)
  if msg.negate then
    cond = { k = "not", cond = cond }
  end
  return self:wrap(inner, { k = "if", cond = cond, steps = (strip(inner)) })
end

function H.rec_wait(self, msg)
  local ok, cerr = self:checkCond(msg.cond)
  if not ok then
    return err("bad_cond", { detail = tostring(cerr) })
  end
  local timeout = msg.timeout
  if timeout ~= nil and not (type(timeout) == "number" and timeout >= 0 and timeout <= route_library.MAX_WAIT_SECS) then
    return err("bad_timeout")
  end
  if #self.rec.steps >= M.MAX_STEPS then
    return err("recording_full")
  end
  self:push({ kind = "block", s = { k = "wait", untilCond = copy(msg.cond), timeout = timeout } })
  return { added = "wait", steps = #self.rec.steps }
end

function H.rec_bp_start(self)
  if self.rec.bp then
    return err("blueprint_active")
  end
  local p = self:poseNow()
  if not p then
    return err("unknown_pose")
  end
  self.rec.bp = { start = p, placements = {} }
  return { blueprint = true, start = p }
end

function H.rec_bp_end(self, msg)
  local bp = self.rec.bp
  if not bp then
    return err("no_blueprint")
  end
  if not route_util.validName(msg.name) then
    return err("bad_name")
  end
  local made = route_blueprint.fromRecording(bp.placements)
  if not route_blueprint.valid(made) then
    return err("empty_blueprint")
  end
  local refused = self:store("blueprints", msg.name, made)
  if refused then
    return refused
  end
  self.rec.bp = nil
  return { name = msg.name, cells = #made.cells, materials = route_blueprint.materials(made) }
end

function H.rec_stop(self)
  local discarded = #self.rec.steps
  self.rec = nil
  self.deps.saveMap(true)
  return { stopped = true, discarded = discarded }
end

-- Runs one rec_* message; returns the ack data (err set on a refusal).
function Recorder:handle(msg)
  local h = H[msg.type]
  if not h then
    return err("unknown_command")
  end
  if msg.type ~= "rec_start" and not self.rec then
    return err("not_recording")
  end
  return h(self, msg)
end

M.returnPlan = returnPlan

return M
