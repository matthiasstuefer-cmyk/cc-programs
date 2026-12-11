-- Pure projection of the watcher's read-only directory into a ui_lib board model.
local watch = require("net_lib.watch")
local draw = require("ui_lib.draw")
local text = require("ui_lib.text")

local M = { WIDE = 50 }

local STATE = {
  error = { order = 1, role = "bad", count = "needYou" },
  silent = { order = 2, role = "hint", count = "silent" },
  wait = { order = 3, role = "focus", count = "waiting" },
  busy = { order = 4, role = "active", count = "working" },
  ok = { order = 5, role = "good" },
  off = { order = 6, role = "hint" },
}

function M.isSilent(peer)
  return peer.gone == true and (peer.newer == true or peer.state ~= "off" or peer.code ~= "stopped")
end

local function columnsFor(width)
  if width >= M.WIDE then
    return {
      { name = "Name", share = 3 }, { name = "State", width = 8 }, { name = "Doing", share = 2 },
      { name = "Extra", share = 2 }, { name = "Since", width = 10 },
    }
  end
  -- At 26 columns, reserve 6 for Name and 10 for Doing. Split any surplus between them.
  local nameWidth = 6 + math.floor(math.max(0, width - 26) / 2)
  return { { name = "Name", width = nameWidth }, { name = "State", width = 8 }, { name = "Doing", share = 1 } }
end

local function byStatus(a, b)
  local aOrder, bOrder = STATE[a.state].order, STATE[b.state].order
  if aOrder ~= bOrder then return aOrder < bOrder end
  if a.program ~= b.program then return a.program < b.program end
  if a.name ~= b.name then return a.name < b.name end
  return a.peer.id < b.peer.id
end

local function disambiguateNames(entries)
  -- Adding a unique ID suffix can collide with another peer's label. Recheck until those labels have suffixes too.
  local changed
  repeat
    local nameCounts = {}
    for _, entry in ipairs(entries) do
      local display = entry.name .. entry.suffix
      nameCounts[display] = (nameCounts[display] or 0) + 1
    end

    changed = false
    for _, entry in ipairs(entries) do
      if entry.suffix == "" and nameCounts[entry.name] > 1 then
        entry.suffix = " #" .. entry.peer.id
        changed = true
      end
    end
  until not changed
end

-- A name without an ID suffix is left whole: each display clips it to its own column. A suffix
-- (the ID that tells two machines apart) must survive the narrowest display, so the name gives way.
local function clippedName(name, suffix, width)
  if suffix == "" then return name end
  if #suffix <= width then
    return text.clip(name, width - #suffix) .. suffix
  end
  return text.clip(name .. suffix, width)
end

local function extraText(peer)
  local parts = {}
  for i = 1, math.min(2, #(peer.values or {})) do
    local value = peer.values[i]
    parts[#parts + 1] = text.clean(value.label) .. " " .. text.clean(value.value)
  end
  parts[#parts + 1] = text.prettyName(peer.program)
  return table.concat(parts, ", ")
end

local function sinceText(since, nowMs)
  if since == nil then return "" end
  local ageSeconds = (nowMs - since) / 1000
  if ageSeconds >= 1000 * 3600 then return "999h+" end
  return text.duration(ageSeconds):match("^%S+")
end

local function tableRow(entry, nameWidth, nowMs, gameHours, wide, heardHours)
  local peer, state = entry.peer, entry.state
  local row = { clippedName(entry.name, entry.suffix, nameWidth), state, "", role = STATE[state].role }
  if wide then row[4], row[5] = "", "" end
  if state == "silent" then
    -- The in-game clock remembered when the peer was last heard; the age conversion assumes 20 TPS
    -- and is only the fallback for a peer without a remembered time.
    local lastHours = heardHours[peer.id]
    if lastHours == nil then
      lastHours = (gameHours - (nowMs - peer.heard) / 1000 * 24 / 1200) % 24
    end
    row[2] = "[SILENT]"
    row[wide and 5 or 3] = "last " .. text.clock(lastHours)
  elseif peer.newer then
    row[2], row[3], row.role = "?", "newer net_lib: update me", "hint"
  else
    row[3] = text.clean(peer.text or peer.code)
    if wide then row[4], row[5] = extraText(peer), sinceText(peer.since, nowMs) end
  end
  return row
end

local function noticeFor(entry)
  local peer = entry.peer
  local heading = entry.name .. entry.suffix
  local detail = text.clean(peer.text)
  if detail == "" then detail = text.clean(peer.code) end
  if detail ~= "" then heading = heading .. ": " .. detail end

  local lines = {}
  for i = 1, math.min(2, #(peer.notices or {})) do
    lines[#lines + 1] = text.clean(peer.notices[i].heading)
  end
  return { heading = heading, text = table.concat(lines, "\n"), role = entry.state == "error" and "bad" or "active" }
end

local function summaryRows(counts)
  local machines = counts.machines == watch.MAX_PEERS and (watch.MAX_PEERS .. "+") or counts.machines
  local rows = { { label = "Machines", value = machines } }
  if counts.working > 0 then rows[#rows + 1] = { label = "Working", value = counts.working } end
  if counts.waiting > 0 then rows[#rows + 1] = { label = "Waiting", value = counts.waiting } end
  if counts.needYou > 0 then rows[#rows + 1] = { label = "Need you", value = counts.needYou } end
  if counts.silent > 0 then rows[#rows + 1] = { label = "Silent", value = counts.silent } end
  return rows
end

function M.build(peers, nowMs, gameHours, width, hiddenBefore, heardHours)
  hiddenBefore = hiddenBefore or {}
  heardHours = heardHours or {}
  local entries = {}
  for _, peer in ipairs(peers) do
    local silent = M.isSilent(peer)
    local hiddenAt = hiddenBefore[peer.id]
    if not (silent and hiddenAt and peer.heard <= hiddenAt) then
      local state = silent and "silent" or (peer.newer and "ok" or peer.state)
      local name = text.prettyName(peer.program or "machine", peer.label)
      local suffix = (peer.label == nil or peer.label == "") and (" #" .. peer.id) or ""
      entries[#entries + 1] = { peer = peer, state = state, program = peer.program or "", name = name, suffix = suffix }
    end
  end
  table.sort(entries, byStatus)
  disambiguateNames(entries)

  local columns = columnsFor(width)
  local nameWidth = draw.columns(columns, width)[1]
  local counts = { machines = #entries, working = 0, waiting = 0, needYou = 0, silent = 0 }
  local items, notices = {}, {}
  local canForget = false
  for i, entry in ipairs(entries) do
    items[i] = tableRow(entry, nameWidth, nowMs, gameHours, width >= M.WIDE, heardHours)
    local state = entry.state
    local count = STATE[state].count
    if count then counts[count] = counts[count] + 1 end
    if state == "error" or state == "wait" then notices[#notices + 1] = noticeFor(entry) end
    if state == "silent" then canForget = true end
  end
  -- Every notice is passed on: the board counts and shows the ones that do not fit.

  local state, headline, headlineRole = "ok", "ALL OK", "good"
  if counts.needYou > 0 then
    state, headline, headlineRole = "error", counts.needYou .. " NEED YOU", "bad"
  elseif counts.waiting > 0 then
    state, headline, headlineRole = "wait", counts.waiting .. " WAIT", "active"
  end
  return {
    state = state, headline = headline, headlineRole = headlineRole,
    rows = summaryRows(counts), table = { columns = columns, items = items, empty = "Waiting for machine status" },
    notices = notices, counts = counts, canForget = canForget,
  }
end

return M
