-- One place for sending a grid with setResults safely, for every vault view that shows stored keys (the
-- Stations screens, the Stock view). The real terminal raises on data it does not accept and keeps the old
-- list; this module makes that harmless:
--   * text limits are applied here (labels, group titles and tooltip lines are cut to 128 characters, a
--     tooltip to 8 lines), so a long saved name can never make the call fail;
--   * an item id the game does not know (a removed mod: the terminal raises "name '...' is not a known
--     item", and only that error) gets one retry with every entry's icon replaced by minecraft:barrier and a label (the entry's
--     own, else the pretty item id), plus one warn notice per player until a send works again.
-- The limits are the mod's (LuaEntryParser.java / Limits.java: MAX_STRING_LENGTH, MAX_TOOLTIP_LINES,
-- MAX_TOOLTIP_LINE_LENGTH); keep them in sync.
local storage = require("cc_storage_terminal.storage_index")

local M = {}

M.MAX_TEXT = 128
M.MAX_TOOLTIP_LINES = 8
M.FALLBACK_ITEM = "minecraft:barrier"
M.MAX_BYTES = 240 * 1024 -- the terminal's results budget is 256 KiB; stop a little short of it
M.MORE_KEY = "@more"
M.MORE_LABEL = "More not shown"
M.NOTICE = "Some items are unknown (removed mod?); shown as barrier"

local UNKNOWN_ITEM = "is not a known item" -- the terminal's error text for an unregistered item id

local warned = setmetatable({}, { __mode = "k" }) -- [api][player] = true while the fallback is showing

-- Text cut to at most `max` bytes (bytes never count fewer than the terminal's characters), with "..."
-- at the cut and no multi-byte character split.
function M.clamp(text, max)
  max = max or M.MAX_TEXT
  text = tostring(text)
  if #text <= max then
    return text
  end
  local cut = max - 3
  while cut > 0 do
    local byte = string.byte(text, cut + 1)
    if byte and byte >= 0x80 and byte < 0xC0 then
      cut = cut - 1 -- the next byte continues a character: cut before it
    else
      break
    end
  end
  return string.sub(text, 1, cut) .. "..."
end

-- Copies of the entries and groups with the text limits applied; the caller's tables stay as they are.
-- Estimated size of one entry in the terminal's budget (the Java parser's count: 16 bytes of overhead, the
-- group id, name, key, label and every tooltip line).
local function entryBytes(entry)
  local bytes = 16 + #(entry.group or "") + #(entry.name or "") + #(entry.key or entry.name or "") + #(entry.label or "")
  for _, line in ipairs(type(entry.tooltip) == "table" and entry.tooltip or {}) do
    bytes = bytes + (type(line) == "string" and #line or 0)
  end
  return bytes
end

-- Keeps the grid under M.MAX_BYTES: the entries from the end are left out and one "More not shown" tile says so
-- (the first entry, the Back tile of the screens, always stays). Returns the entries and groups.
function M.fit(entries, groups)
  local total = 0
  for _, group in ipairs(groups or {}) do
    total = total + 16 + #(group.id or "") + #(group.title or "")
  end
  local sizes = {}
  for i, entry in ipairs(entries) do
    sizes[i] = entryBytes(entry)
    total = total + sizes[i]
  end
  if total <= M.MAX_BYTES then
    return entries, groups
  end
  local more = { name = M.FALLBACK_ITEM, key = M.MORE_KEY, count = 0, label = M.MORE_LABEL,
    tooltip = { "Type in the search box to narrow the list" } }
  local reserve = entryBytes(more) + 16
  local keep = #entries
  while keep > 1 and total + reserve > M.MAX_BYTES do
    total = total - sizes[keep]
    keep = keep - 1
  end
  local out = {}
  for i = 1, keep do
    out[i] = entries[i]
  end
  more.group = out[keep] and out[keep].group or (groups and groups[#groups] and groups[#groups].id) or nil
  out[#out + 1] = more
  return out, groups
end

local function sanitize(entries, groups)
  local outGroups
  if groups then
    outGroups = {}
    for i, group in ipairs(groups) do
      local copy = {}
      for field, value in pairs(group) do
        copy[field] = value
      end
      if type(copy.title) == "string" then
        copy.title = M.clamp(copy.title)
      end
      outGroups[i] = copy
    end
  end
  local outEntries = {}
  for i, entry in ipairs(entries) do
    local copy = {}
    for field, value in pairs(entry) do
      copy[field] = value
    end
    if type(copy.label) == "string" then
      copy.label = M.clamp(copy.label)
    end
    if type(copy.tooltip) == "table" then
      local lines = {}
      for n = 1, math.min(#copy.tooltip, M.MAX_TOOLTIP_LINES) do
        lines[n] = type(copy.tooltip[n]) == "string" and M.clamp(copy.tooltip[n]) or copy.tooltip[n]
      end
      copy.tooltip = lines
    end
    outEntries[i] = copy
  end
  return M.fit(outEntries, outGroups)
end

local function barriers(entries)
  local out = {}
  for i, entry in ipairs(entries) do
    local copy = {}
    for field, value in pairs(entry) do
      copy[field] = value
    end
    local label = entry.label
    if label == nil and type(entry.name) == "string" then
      local ok, text = pcall(storage.prettyName, entry.name)
      label = ok and text or entry.name
    end
    -- The key defaults to the name, and every barrier has the same name: keep the key the entry has (or
    -- would have had), so entries without an explicit key stay unique.
    copy.key = entry.key or entry.name
    copy.name = M.FALLBACK_ITEM
    copy.label = label and M.clamp(label) or nil
    copy.slot, copy.glint, copy.craftable = nil, nil, nil
    out[i] = copy
  end
  return out
end

-- Sends the grid. api needs terminal.setResults, notify(text, color, heading) and updateStatus(); heading is
-- the notice's heading. Returns true when something was sent (also as barriers), else false and the error.
function M.send(api, player, entries, groups, heading)
  entries, groups = sanitize(entries, groups)
  local ok, err = pcall(api.terminal.setResults, player, entries, groups)
  if ok then
    if warned[api] then
      warned[api][player] = nil
    end
    return true
  end
  if not string.find(tostring(err), UNKNOWN_ITEM, 1, true) then
    return false, err -- any other failure is the caller's to see: no retry, no notice
  end
  local retried, err2 = pcall(api.terminal.setResults, player, barriers(entries), groups)
  if not retried then
    return false, err2 or err
  end
  warned[api] = warned[api] or {}
  if not warned[api][player] then
    warned[api][player] = true
    api.notify(M.NOTICE, colors.orange, heading)
    api.updateStatus()
  end
  return true
end

return M
