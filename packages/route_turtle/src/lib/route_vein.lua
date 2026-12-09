-- Route turtle followVein runner (route_shapes): depth-first through matching blocks
-- from what the turtle sees, claiming each block in progress before digging it, then
-- back along the claimed cells to the start. Uses the shape run sh of route_shape_move;
-- route_shapes owns validation, progress, the fuel estimate (sh:need()) and parking.
local route_travel = require("src.lib.route_travel")
local move = require("src.lib.route_shape_move")
local route_steps = require("src.lib.route_steps")
local route_util = require("src.lib.route_util")

local M = {}

local DIRS = route_util.DIRS
local lkey, same, here, skip = move.lkey, move.same, move.here, move.skip
local stepTo, poseFailure, fromTriple, walkStack = move.stepTo, move.poseFailure, move.fromTriple, move.walkStack
local fail, save = route_steps.fail, route_steps.save
local itemMatches = route_util.itemMatches

-- A matching neighbour of cur to dig next (within maxDistance, not protected: those are
-- skipped), checking up, down, then front and the other sides by turning right.
local function findMatch(sh, cur, onStack)
  local r, s = sh.r, sh.step
  local t, pose = r.ctx.turtle, r.ctx.pose
  local function candidate(p, dir)
    if onStack[lkey(p)] or math.abs(p.fw) + math.abs(p.rt) + math.abs(p.h) > s.maxDistance then
      return nil
    end
    local solid, info = t[DIRS[dir].inspect]()
    if not (solid and itemMatches(info, s.match)) then
      return nil
    end
    if route_travel.isProtected(info, r.ctx.cfg) then
      local ok, f = skip(sh, p, info.name, "protected")
      if not ok then
        return nil, f
      end
      return nil
    end
    return p
  end
  for _, dh in ipairs({ 1, -1 }) do
    local p, f = candidate({ fw = cur.fw, rt = cur.rt, h = cur.h + dh }, dh > 0 and "up" or "down")
    if p or f then
      return p, f
    end
  end
  local f0 = (pose:get().f - sh.prog.start.f) % 4
  for turn = 0, 3 do
    local rel = (f0 + turn) % 4
    local p = { fw = cur.fw, rt = cur.rt, h = cur.h }
    if rel == 0 then
      p.fw = p.fw + 1
    elseif rel == 1 then
      p.rt = p.rt + 1
    elseif rel == 2 then
      p.fw = p.fw - 1
    else
      p.rt = p.rt - 1
    end
    if not onStack[lkey(p)] and math.abs(p.fw) + math.abs(p.rt) + math.abs(p.h) <= s.maxDistance then
      local ok, why = pose:face((sh.prog.start.f + rel) % 4)
      if not ok then
        return nil, poseFailure(r, why) or { reason = "turn_failed" }
      end
      local found, f = candidate(p, "front")
      if found or f then
        return found, f
      end
    end
  end
  return nil
end

-- followVein: depth-first through matching neighbours, claiming each block in progress
-- before digging it and stepping back along the stack, so it ends at the start.
function M.run(sh)
  local prog, s = sh.prog, sh.step
  if prog.parked then
    -- Parked at the start for fuel: walk back out to where the vein stopped.
    local ok, f = walkStack(sh, #prog.stack)
    if not ok then
      return ok, f
    end
    prog.parked = nil
    ok, f = save(sh.r)
    if not ok then
      return ok, f
    end
  end
  for _ = 1, 2 * s.maxBlocks + 2 do
    if route_steps.aborted(sh.r) then
      return fail("aborted")
    end
    local top = fromTriple(prog.stack[#prog.stack])
    local parent = prog.stack[#prog.stack - 1]
    local claiming = parent ~= nil and same(here(sh), fromTriple(parent))
    local there, f = stepTo(sh, top)
    if there == nil then
      return false, f
    elseif not there and not claiming then
      return fail("shape_blocked", { detail = "cannot step back along the vein" })
    end
    local nextCell
    -- Fuel guard: the unclaimed blocks plus the way back along the stack, plus the margin.
    local level = there and prog.n < s.maxBlocks and move.fuel(sh.r)
    if level and level < sh:need() then
      return fail("shape_low_fuel")
    end
    if there and prog.n < s.maxBlocks then
      local onStack = {}
      for _, c in ipairs(prog.stack) do
        onStack[lkey(fromTriple(c))] = true
      end
      nextCell, f = findMatch(sh, top, onStack)
      if f then
        return false, f
      end
    end
    if nextCell then
      prog.stack[#prog.stack + 1] = { nextCell.fw, nextCell.rt, nextCell.h }
      prog.n = prog.n + 1
    elseif #prog.stack == 1 then
      return true
    else
      prog.stack[#prog.stack] = nil
      if not there then
        -- The claimed cell could not be entered: it stays as it is, and the walk goes on.
        local sk, sf = skip(sh, top, nil, "unreachable")
        if not sk then
          return sk, sf
        end
      end
    end
    local ok, sf = save(sh.r)
    if not ok then
      return ok, sf
    end
  end
  return fail("shape_limit")
end

return M
