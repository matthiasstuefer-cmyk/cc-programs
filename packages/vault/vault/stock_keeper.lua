-- The stock keeper's scheduling logic: which targets are due this tick (round-robin, capped), the
-- back-off after a failed restock, and the spare function the crafter uses to keep targets intact.
-- No peripherals and no clock: callers pass `now` (seconds) and a countOf(key) function.
local M = {}

M.MAX_PER_TICK = 8
M.BACKOFF_SECONDS = 300

function M.new()
  return { cursor = nil, backoff = {} }
end

-- Starts a back-off for `key`, remembering how many of it there were.
function M.failed(keeper, key, count, now)
  keeper.backoff[key] = { count = count, since = now }
end

-- True while the back-off runs: under BACKOFF_SECONDS old and the count unchanged.
function M.backoffActive(keeper, key, countOf, now)
  local entry = keeper.backoff[key]
  if not entry then
    return false
  end
  if now - entry.since >= M.BACKOFF_SECONDS or countOf(key) ~= entry.count then
    keeper.backoff[key] = nil
    return false
  end
  return true
end

-- Returns an array of { key, missing } for targets below their amount. Sorted key order, continuing
-- after the last key handed out by the previous call and wrapping; keys in back-off are skipped and
-- do not count against MAX_PER_TICK.
function M.due(keeper, store, countOf, now)
  local keys = {}
  for key in pairs(store.targets) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  local start = 1
  if keeper.cursor then
    for index, key in ipairs(keys) do
      if key > keeper.cursor then
        start = index
        break
      end
      start = index + 1
    end
  end
  local out = {}
  local total = #keys
  for step = 0, total - 1 do
    if #out >= M.MAX_PER_TICK then
      break
    end
    local key = keys[(start - 1 + step) % total + 1]
    local have = countOf(key)
    local target = store.targets[key]
    if have < target and not M.backoffActive(keeper, key, countOf, now) then
      out[#out + 1] = { key = key, missing = target - have }
      keeper.cursor = key
    end
  end
  return out
end

-- Returns fn(key) = how many of the item can be used without dipping into its target or reservations.
function M.spare(store, countOf, reservedOf)
  return function(key)
    return math.max(0, countOf(key) - reservedOf(key) - (store.targets[key] or 0))
  end
end

return M
