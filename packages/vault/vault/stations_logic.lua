-- vault stations: the pure rules. Import amounts, shrinking pushed protection, fair shares of a scarce
-- item between stations, inventory signatures, contents previews and the drop-detection state machine
-- of the setup window. No peripherals and no clock: callers pass the data in.
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.DETECT_CALLS = 12 -- 2 baseline polls + 10 detection polls

-- What import may take from a station: everything above the larger of the keep and the pushed amount.
function M.importAmount(have, keep, pushed)
  local protected = math.max(keep or 0, pushed or 0)
  return math.max(0, (have or 0) - protected)
end

-- Pushed protection can only shrink: each kind becomes min(n, haveOf(key)), entries at 0 go.
-- Returns the new table and whether anything changed (a smaller amount or a dropped entry).
function M.shrinkPushed(pushed, haveOf)
  local out, changed = {}, false
  for key, n in pairs(pushed or {}) do
    local now = math.min(n, haveOf(key) or 0)
    if now > 0 then
      out[key] = now
    end
    if now ~= n then
      changed = true
    end
  end
  return out, changed
end

-- Max-min fair split of `supply` whole items over needs = { { id, need >= 1 }, ... }.
-- Returns grants (id -> items) and the new cursor (the last id given a leftover single item).
function M.fairShares(supply, needs, cursor)
  local grants, total = {}, 0
  for _, entry in ipairs(needs) do
    grants[entry.id] = 0
    total = total + entry.need
  end
  supply = math.max(0, supply or 0)
  if total <= supply then
    for _, entry in ipairs(needs) do
      grants[entry.id] = entry.need
    end
    return grants, cursor
  end
  local sorted = {}
  for index, entry in ipairs(needs) do
    sorted[index] = entry
  end
  table.sort(sorted, function(a, b)
    if a.need ~= b.need then
      return a.need < b.need
    end
    return a.id < b.id
  end)
  local remaining = supply
  local open = {} -- stations that need more than the equal share
  local level = 0
  for index, entry in ipairs(sorted) do
    local share = math.floor(remaining / (#sorted - index + 1))
    if entry.need <= share then
      grants[entry.id] = entry.need
      remaining = remaining - entry.need
    else
      level = share
      for rest = index, #sorted do
        open[#open + 1] = sorted[rest].id
      end
      break
    end
  end
  if #open == 0 then
    return grants, cursor
  end
  for _, id in ipairs(open) do
    grants[id] = level
  end
  local leftover = remaining - level * #open
  if leftover > 0 then
    table.sort(open)
    local ordered = {}
    for _, id in ipairs(open) do
      if cursor == nil or id > cursor then
        ordered[#ordered + 1] = id
      end
    end
    for _, id in ipairs(open) do
      if cursor ~= nil and id <= cursor then
        ordered[#ordered + 1] = id
      end
    end
    for index = 1, leftover do
      local id = ordered[index]
      grants[id] = grants[id] + 1
      cursor = id
    end
  end
  return grants, cursor
end

-- A short fingerprint of an inventory list(): total count, occupied slots, sorted item names.
-- nil when the call failed.
function M.signature(list)
  if list == nil then
    return nil
  end
  local count, slots, seen, names = 0, 0, {}, {}
  for _, item in pairs(list) do
    count = count + (item.count or 0)
    slots = slots + 1
    if not seen[item.name] then
      seen[item.name] = true
      names[#names + 1] = item.name
    end
  end
  table.sort(names)
  return count .. ":" .. slots .. ":" .. table.concat(names, ",")
end

-- "<count> <pretty name>" per item kind, biggest first, never more than maxLines lines
-- (the last one reads "+N more" when kinds were cut); { "Empty" } for none.
function M.previewLines(list, maxLines)
  maxLines = maxLines or 8
  if maxLines < 1 then
    return {}
  end
  local totals, names = {}, {}
  for _, item in pairs(list or {}) do
    if totals[item.name] == nil then
      totals[item.name] = 0
      names[#names + 1] = item.name
    end
    totals[item.name] = totals[item.name] + (item.count or 0)
  end
  if #names == 0 then
    return { "Empty" }
  end
  table.sort(names, function(a, b)
    if totals[a] ~= totals[b] then
      return totals[a] > totals[b]
    end
    return a < b
  end)
  local shown = #names
  if shown > maxLines then
    -- room for the "+N more" line only from 2 lines up; one line shows just the first kind
    shown = maxLines >= 2 and maxLines - 1 or math.max(0, maxLines)
  end
  local lines = {}
  for index = 1, shown do
    lines[index] = totals[names[index]] .. " " .. storage.prettyName(names[index])
  end
  if shown < #names and maxLines >= 2 then
    lines[#lines + 1] = "+" .. (#names - shown) .. " more"
  end
  return lines
end

-- Detection state machine: see the spec "Setting up a station". candidates is an array of names.
function M.newDetect(candidates)
  local d = { candidates = {}, phase = "baseline1", calls = 0, busy = {}, ignored = {}, reference = {} }
  for index, name in ipairs(candidates) do
    d.candidates[index] = name
  end
  return d
end

-- Vault's own moves: this inventory is never reported as a detection.
function M.ignore(d, name)
  d.ignored[name] = true
end

-- Vault's own change to an inventory (a deposit, a take): its reference signature becomes `sig` so the
-- change is not reported as a drop later. No detection happens here, a finished run is left alone and a
-- busy name stays busy (rebase only moves the reference).
function M.rebase(d, name, sig)
  if d.phase == "done" or sig == nil then
    return
  end
  d.reference[name] = sig
end

local function result(d, detected, timedOut)
  return { detected = detected, timedOut = timedOut, busy = d.busy, phase = d.phase }
end

-- snapshots: candidate name -> signature (nil value = the list call failed).
function M.feed(d, snapshots)
  if d.phase == "done" then
    return d.final
  end
  d.calls = d.calls + 1
  if d.calls == 1 then
    for _, name in ipairs(d.candidates) do
      d.reference[name] = snapshots[name]
    end
    d.phase = "baseline2"
    return result(d, {}, false)
  end
  if d.calls == 2 then
    for _, name in ipairs(d.candidates) do
      local first, second = d.reference[name], snapshots[name]
      if first == nil or second == nil or first ~= second then
        d.busy[name] = true
      end
      d.reference[name] = second
    end
    d.phase = "detect"
    return result(d, {}, false)
  end
  local detected = {}
  for _, name in ipairs(d.candidates) do
    local now = snapshots[name]
    if not d.busy[name] and not d.ignored[name] and now ~= nil and now ~= d.reference[name] then
      detected[#detected + 1] = name
    end
  end
  table.sort(detected)
  local timedOut = false
  if #detected > 0 then
    d.phase = "done"
  elseif d.calls >= M.DETECT_CALLS then
    d.phase = "done"
    timedOut = true
  end
  local out = result(d, detected, timedOut)
  if d.phase == "done" then
    d.final = out
  end
  return out
end

return M
