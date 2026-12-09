-- Bounded A* over (x, y, z, facing) for the route turtle's cell map.
-- The turtle never moves backwards: actions are forward, up, down, turnLeft, turnRight.
local M = {}

M.DEFAULTS = {
  moveCost = 2,
  turnCost = 1,
  unknownCost = 6,
  digCost = 20,
  nodeLimit = 4000,
  yieldEvery = 200,
}

local VEC = require("src.lib.route_util").VEC

-- Yields to the scheduler so a long search cannot hit "too long without yielding".
-- Only events named route_yield survive the filtered pull; other events that arrive
-- during the search are discarded by CC (it re-queues nothing). Callers that must
-- keep other events pass opts.yield with their own pattern.
local function defaultYield()
  os.queueEvent("route_yield")
  os.pullEvent("route_yield")
end

-- Binary min-heap of node ids ordered by (f, seq); seq is the insertion order.
local function heapPush(heap, fs, seqs, id, f, seq)
  local n = heap.n + 1
  heap.n = n
  fs[id], seqs[id] = f, seq
  local items = heap.items
  items[n] = id
  while n > 1 do
    local p = math.floor(n / 2)
    local a, b = items[n], items[p]
    if fs[a] < fs[b] or (fs[a] == fs[b] and seqs[a] < seqs[b]) then
      items[n], items[p] = b, a
      n = p
    else
      break
    end
  end
end

local function heapPop(heap, fs, seqs)
  local items = heap.items
  local top = items[1]
  local n = heap.n
  items[1] = items[n]
  items[n] = nil
  n = n - 1
  heap.n = n
  local i = 1
  while i * 2 <= n do
    local l, r, s = i * 2, i * 2 + 1, i
    if l <= n then
      local a, b = items[l], items[s]
      if fs[a] < fs[b] or (fs[a] == fs[b] and seqs[a] < seqs[b]) then
        s = l
      end
    end
    if r <= n then
      local a, b = items[r], items[s]
      if fs[a] < fs[b] or (fs[a] == fs[b] and seqs[a] < seqs[b]) then
        s = r
      end
    end
    if s == i then
      break
    end
    items[i], items[s] = items[s], items[i]
    i = s
  end
  return top
end

function M.moves(actions)
  local n = 0
  for _, a in ipairs(actions) do
    if a ~= "turnLeft" and a ~= "turnRight" then
      n = n + 1
    end
  end
  return n
end

-- Returns "known", "unknown", "dig" or nil (not enterable) for the cell at x,y,z.
-- A currently blocked cell is "dig" only when the caller's diggable(x, y, z, cell) says so.
local function classify(map, x, y, z, now, allowUnknown, diggable)
  local cell = map:get(x, y, z)
  if not cell then
    return allowUnknown and "unknown" or nil
  end
  if cell.s == "b" and map:isBlocked(x, y, z, now) then
    if diggable and diggable(x, y, z, cell) then
      return "dig"
    end
    return nil
  end
  return "known"
end

-- from = { x, y, z, f }; goal = { x, y, z, f = nil|0..3 }.
-- opts.diggable(x, y, z, cell) -> bool lets blocked cells be entered at opts.digCost.
-- Returns { actions, moves } or nil, "no_path" | "node_limit".
function M.find(map, from, goal, opts)
  opts = opts or {}
  local D = M.DEFAULTS
  local moveCost = opts.moveCost or D.moveCost
  local turnCost = opts.turnCost or D.turnCost
  local unknownCost = opts.unknownCost or D.unknownCost
  local nodeLimit = opts.nodeLimit or D.nodeLimit
  local yieldEvery = opts.yieldEvery or D.yieldEvery
  local yield = opts.yield or defaultYield
  local allowUnknown = opts.allowUnknown and true or false
  local diggable = opts.diggable
  local digCost = opts.digCost or D.digCost
  local cost = { known = moveCost, unknown = unknownCost, dig = digCost }
  local now = opts.now or (os.epoch("utc") / 1000)

  local gx, gy, gz, gf = goal.x, goal.y, goal.z, goal.f
  if not classify(map, gx, gy, gz, now, allowUnknown, diggable) then
    return nil, "no_path"
  end

  local function h(x, y, z)
    return (math.abs(x - gx) + math.abs(y - gy) + math.abs(z - gz)) * moveCost
  end

  local heap = { items = {}, n = 0 }
  local fs, seqs = {}, {}
  local best, parent, how = {}, {}, {}
  local closed = {}
  local seq = 0

  local function id(x, y, z, f)
    return x .. "," .. y .. "," .. z .. "," .. f
  end

  local startId = id(from.x, from.y, from.z, from.f)
  best[startId] = 0
  -- node data kept by id so the heap holds plain strings
  local nodes = { [startId] = { from.x, from.y, from.z, from.f } }
  heapPush(heap, fs, seqs, startId, h(from.x, from.y, from.z), seq)

  local function push(nid, x, y, z, f, g, par, act)
    if best[nid] and best[nid] <= g then
      return
    end
    best[nid] = g
    parent[nid], how[nid] = par, act
    nodes[nid] = { x, y, z, f }
    seq = seq + 1
    heapPush(heap, fs, seqs, nid, g + h(x, y, z), seq)
  end

  local expansions = 0
  while heap.n > 0 do
    local cur = heapPop(heap, fs, seqs)
    if not closed[cur] then
      closed[cur] = true
      local n = nodes[cur]
      local x, y, z, f = n[1], n[2], n[3], n[4]
      if x == gx and y == gy and z == gz and (gf == nil or f == gf) then
        local actions = {}
        local at = cur
        while parent[at] do
          actions[#actions + 1] = how[at]
          at = parent[at]
        end
        for i = 1, math.floor(#actions / 2) do
          actions[i], actions[#actions - i + 1] = actions[#actions - i + 1], actions[i]
        end
        return { actions = actions, moves = M.moves(actions) }
      end

      expansions = expansions + 1
      if expansions > nodeLimit then
        return nil, "node_limit"
      end
      if expansions % yieldEvery == 0 then
        yield()
      end

      local g = best[cur]
      local v = VEC[f]
      local kind = classify(map, x + v.x, y, z + v.z, now, allowUnknown, diggable)
      if kind then
        local nx, nz = x + v.x, z + v.z
        push(id(nx, y, nz, f), nx, y, nz, f, g + cost[kind], cur, "forward")
      end
      kind = classify(map, x, y + 1, z, now, allowUnknown, diggable)
      if kind then
        push(id(x, y + 1, z, f), x, y + 1, z, f, g + cost[kind], cur, "up")
      end
      kind = classify(map, x, y - 1, z, now, allowUnknown, diggable)
      if kind then
        push(id(x, y - 1, z, f), x, y - 1, z, f, g + cost[kind], cur, "down")
      end
      local lf, rf = (f + 3) % 4, (f + 1) % 4
      push(id(x, y, z, lf), x, y, z, lf, g + turnCost, cur, "turnLeft")
      push(id(x, y, z, rf), x, y, z, rf, g + turnCost, cur, "turnRight")
    end
  end
  return nil, "no_path"
end

return M
