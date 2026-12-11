-- tree_farm.status: the status and notice records the cycle and the recovery write into the saved state and the
-- status board renders. One place for the codes, so the writers and the screen agree.
--
--   state.status  = { code, detail }   what the turtle is doing or why it stopped; one at a time
--   state.notices = { [code] = detail } warnings that stay until their cause is gone (delivery_full, no_growth, ...)
-- `detail` is a flat table of scalars (names, numbers), never a pre-formatted sentence: the screen words it.
--
-- Every user-visible line of the program lives in this file: MESSAGES (entry program and main), statusText and
-- noticeText (the codes below) and model (board data).
--
-- Status codes: paused (a net_lib command; state off), waiting, chopping, planting, delivering, plant_failed, blocked, low_fuel, need_fuel, no_chest,
--   delivery_full, inventory_full, out_of_saplings, cap_reached, save_failed, lost, refused, unknown_species,
--   bad_size, bad_extra_species, bad_state, no_tool, bad_soil, spot_blocked.
-- Notice codes: no_chest (top-up skipped), delivery_full, no_furnace, furnace_blocked, furnace_full, no_growth, limbs_left, cap_reached, mixed_saplings, block_above, no_collector,
--   recovered_from_lost, low_fuel_start, out_of_saplings, no_tool, collector_needed, sapling_surplus, saplings_spilled.
local text = require("ui_lib.text")
local pair_prompt = require("ui_lib.pair_prompt")

local M = {}

M.STATUS_CODES = { "paused", "waiting", "chopping", "planting", "delivering", "plant_failed", "blocked", "low_fuel", "need_fuel", "no_chest",
  "delivery_full", "inventory_full", "out_of_saplings", "cap_reached", "save_failed", "lost", "refused", "unknown_species",
  "bad_size", "bad_extra_species", "bad_state", "no_tool", "bad_soil", "spot_blocked" }
-- Highest priority first, as listed in docs/tree-farm.md.
M.NOTICE_CODES = { "no_chest", "delivery_full", "no_furnace", "furnace_blocked", "furnace_full", "cap_reached", "no_tool", "saplings_spilled", "out_of_saplings",
  "low_fuel_start", "collector_needed", "sapling_surplus", "no_growth", "block_above", "no_collector",
  "limbs_left", "mixed_saplings", "recovered_from_lost" }

-- Lines of the entry program and tree_farm.main. %s are filled by string.format at the call site.
M.MESSAGES = {
  usage = "Usage: tree_farm [status | reset | unpair | install [force] | update]",
  installed = "Installed startup.lua: tree_farm starts after every reboot.",
  startup_foreign = "startup.lua already exists and was not written by tree_farm.",
  startup_keep = "Keep it, or replace it with: tree_farm install force",
  startup_cannot_write = "Cannot write startup.lua",
  notices_heading = "Notices",
  deliver_invalid = 'must be "logs" or "charcoal"',
  none = "none",
  first_run = "Add a sapling in front, in the turtle, or in the collector behind it.",
  preflight_no_chest = "No delivery chest below the turtle: put a chest or barrel under it. Nothing is dropped until it is there.",
  config_error = "Cannot start: %s (fix or delete /tree_farm.cfg)",
  state_version = "Cannot start: %s has version %s, this program writes version %d. The file is left as it is.",
  state_unreadable = "Cannot start: %s exists but cannot be read. Delete it to start from scratch.",
  pose_error = "Cannot start: %s cannot be read (%s). Delete it, with the turtle at home, to start from scratch.",
  no_turtle = "tree_farm runs on a turtle: no turtle API found.",
  stopped = "tree_farm stopped.",
  no_net_lib = "net_lib is missing: run `install tree_farm` once more",
  reset_not_home = "Reset refused: the turtle is not at home or does not know where it is. Nothing was changed. "
    .. "Bring it home by hand or reboot it so it can search for home, then run tree_farm reset again.",
  reset_nothing = "Nothing to reset: no species, chop or notices are saved.",
  reset_species = "Forgot the species %s.",
  reset_chop = "Discarded the saved chop: mode %s, %s moves, %s steps of path. Logs of that tree may still stand.",
  reset_notices = "Cleared the status and the notices: %s.",
  reset_done = "Reset done: the next start picks the species again.",
  reset_save_failed = "Reset failed: cannot write the state file.",
  unpair_none = "No computer is paired with this turtle.",
  unpair_done = "Unpaired %d computer(s). A running tree_farm keeps them until it is restarted.",
  unpair_failed = "Could not unpair: %s. %d computer(s) still command this turtle.",
  no_net_lib_unpair = "net_lib is missing: nothing to unpair.",
  pair_heading = "Pair request",
  unpair_board_done = "Unpaired %d computer(s).",
  unpair_board_failed = "Unpair failed (trust file)", -- a toast is one line: short, never cut off
  pose_home = "at home",
  pose_away = "away from home (f=%s r=%s y=%s)",
  pose_unknown = "unknown",
}

-- The state of each status code, shared by the screen badge and net_lib presence (spec "Status vocabulary"): only
-- error turns red; unlisted codes are errors. One short heading per notice code for watchers (the notice sentences
-- stay in noticeText).
M.STATE_OF = {
  waiting = "ok", paused = "off",
  chopping = "busy", planting = "busy", delivering = "busy",
  low_fuel = "wait", need_fuel = "wait", no_chest = "wait", delivery_full = "wait", inventory_full = "wait",
  out_of_saplings = "wait", cap_reached = "wait", no_tool = "wait",
  blocked = "error", lost = "error", save_failed = "error", refused = "error", plant_failed = "error",
  unknown_species = "error", bad_size = "error", bad_extra_species = "error", bad_state = "error",
  bad_soil = "error", spot_blocked = "error",
}
M.NOTICE_HEADING = {
  no_chest = "No delivery chest", delivery_full = "Delivery chest full", no_furnace = "No furnace", furnace_full = "Furnace full", furnace_blocked = "Charcoal waiting",
  no_growth = "No growth",
  limbs_left = "Logs left in trees", cap_reached = "Move cap reached", mixed_saplings = "Mixed saplings",
  block_above = "Block above", no_collector = "No collector", recovered_from_lost = "Recovered from lost",
  low_fuel_start = "Low fuel", out_of_saplings = "Out of saplings", no_tool = "No tool",
  collector_needed = "Collector needed", sapling_surplus = "Sapling surplus", saplings_spilled = "Saplings spilled",
}
local MAX_PRESENCE_NOTICES = 4

local function sameDetail(a, b)
  a, b = a or {}, b or {}
  for k, v in pairs(a) do
    if b[k] ~= v then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

-- Sets the current status. Returns true when it changed (the caller saves the state then; an unchanged
-- status costs nothing, so a waiting turtle does no file writes).
function M.set(state, code, detail)
  local old = state.status
  if old and old.code == code and sameDetail(old.detail, detail) then
    return false
  end
  state.status = { code = code, detail = detail or {} }
  return true
end

-- Sets (detail table) or clears (nil) a notice. Returns true when it changed.
function M.notice(state, code, detail)
  state.notices = state.notices or {}
  local old = state.notices[code]
  if detail == nil then
    state.notices[code] = nil
    return old ~= nil
  end
  if old ~= nil and sameDetail(old, detail) then
    return false
  end
  state.notices[code] = detail
  return true
end

-- Texts -------------------------------------------------------------------------------------------------------------

local function scalar(v, default)
  if type(v) == "string" or type(v) == "number" then
    return (tostring(v):gsub("[%w_.-]+:[%w_./-]+", text.prettyName))
  end
  return default or "?"
end

function M.configError(reason)
  return string.format(M.MESSAGES.config_error, scalar(reason))
end

local function name(v, default)
  return type(v) == "string" and text.prettyName(v) or default or "?"
end

-- What to put in: after the first start only logs of the species are burned (other fuel once, at the first start).
function M.fuelAdvice(d)
  return "Put " .. name(d.species, "the species'") .. " logs into the turtle; other fuel is only burned at the first start."
end

local function spotLabel(cell)
  return cell and cell ~= "S" and (" at spot " .. scalar(cell)) or ""
end

local STATUS_TEXT = {
  paused = function() return "Paused" end,
  waiting = function() return "Waiting for the tree to grow." end,
  chopping = function() return "Chopping." end,
  planting = function() return "Planting." end,
  delivering = function() return "Delivering to the chest below." end,
  plant_failed = function(d) return "Cannot plant: " .. scalar(d.reason) .. "." end,
  bad_soil = function(d)
    return "Bad soil" .. spotLabel(d.cell) .. ": " .. name(d.name) .. ". Replace it with dirt to resume planting."
  end,
  spot_blocked = function(d)
    return "Cannot plant" .. spotLabel(d.cell) .. ". Check the soil and clear the spot. Retrying each poll."
  end,
  blocked = function(d)
    if d.name then
      return "Blocked: " .. name(d.name) .. " is in front of the turtle; it is not a sapling or log of the species and is never dug."
    end
    return "Blocked in the tree by a block that is never dug; the chop is tried again later."
  end,
  low_fuel = function(d) return "Low fuel (" .. scalar(d.fuel) .. "): the chop waits, there is no log to burn." end,
  need_fuel = function(d)
    return "Needs fuel: " .. scalar(d.fuel) .. " is below " .. scalar(d.need) .. ". " .. M.fuelAdvice(d)
  end,
  no_chest = function() return "No delivery chest below the turtle. Nothing is dropped until there is one." end,
  delivery_full = function() return "Delivery chest full: chopping waits for room. Nothing is dropped." end,
  inventory_full = function() return "Inventory full: waiting for room to chop." end,
  out_of_saplings = function(d)
    if d.first then
      return M.MESSAGES.first_run
    end
    return "Out of saplings: add some, or wait until the leaves drop them."
  end,
  cap_reached = function(d)
    return "Move cap reached after " .. scalar(d.moves) .. " moves: the chop is saved. At home, tree_farm reset discards it."
  end,
  save_failed = function() return "Cannot save the state file." end,
  lost = function(d)
    if d.reason == "no_tool" then
      return "The turtle is lost and has no tool to dig with: equip a pickaxe or axe, then reboot it (Ctrl+R) so it can "
        .. "search for home again."
    end
    return "The turtle is lost (" .. scalar(d.reason) .. ") and needs a reboot to retry the search after the problem "
      .. "(fuel, blocked path) is fixed."
  end,
  refused = function(d) return name(d.species) .. " is not supported: " .. scalar(d.reason) .. "." end,
  unknown_species = function(d) return "Unknown sapling " .. name(d.name) .. ": " .. scalar(d.hint) .. "." end,
  bad_size = function(d)
    return name(d.species) .. " needs size " .. scalar(d.allowed) .. " but the config says " .. scalar(d.size) .. "."
  end,
  bad_extra_species = function(d) return "Bad extraSpecies entry " .. name(d.name) .. ": " .. scalar(d.reason) .. "." end,
  no_tool = function()
    return "No tool to dig with: the turtle needs a pickaxe or axe equipped. Put one on it; the chop starts by itself."
  end,
  bad_state = function(d) return "The saved state cannot be used: " .. scalar(d.reason) .. "." end,
}

local NOTICE_TEXT = {
  no_chest = function() return "No delivery chest below the turtle: the sapling top-up is skipped." end,
  delivery_full = function() return "Delivery chest full. Make room for wood." end,
  no_furnace = function() return "No furnace beside the turtle: logs go into the chest as they are. Put it on the tool's side if a modem is fitted." end,
  furnace_full = function() return "Furnace full: logs wait in the chest until it has room." end,
  furnace_blocked = function() return "Charcoal waits in the furnace: the delivery chest is full. Make room." end,
  no_growth = function(d)
    local where = d.size == 2 and "all four saplings are in place, " or ""
    return "No growth for " .. scalar(d.minutes) .. " min: " .. where
      .. "check light level 9 at the cell above the sapling and the free space."
  end,
  limbs_left = function(d) return scalar(d.count) .. " logs were left in trees after reboots." end,
  cap_reached = function(d)
    return "A chop hit its move cap (" .. scalar(d.moves) .. " moves) and is saved; tree_farm reset at home discards it."
  end,
  no_tool = function() return "No tool to dig with: equip a pickaxe or axe, trees cannot be chopped." end,
  collector_needed = function(d)
    local species = name(d.species, "This species")
    local why = d.measured == false and " ran out of saplings." or " needs a sapling collector."
    return species .. why .. " Put a chest or barrel behind the turtle."
  end,
  mixed_saplings = function() return "Different saplings found. The lowest slot decided the species." end,
  sapling_surplus = function(d)
    return scalar(d.count) .. " surplus saplings are still in the turtle. Make room in the collector behind it."
  end,
  saplings_spilled = function()
    return "Collector removed during return. Saplings may have spilled behind the turtle."
  end,
  block_above = function() return "Block above the turtle: remove it to give the tree room to grow." end,
  no_collector = function(d)
    if d.size == 2 then
      return "No collector behind: no sapling top-up."
    end
    return "No collector behind: no sapling top-up, and a reboot in the middle of a chop may leave the turtle lost"
  end,
  recovered_from_lost = function(d)
    return "Recovered from lost: an interrupted " .. scalar(d.kind) .. (d.op and (" (" .. scalar(d.op) .. ")") or "") .. " was dropped."
  end,
  low_fuel_start = function(d)
    return "Fuel is below " .. scalar(d.need) .. ". " .. M.fuelAdvice(d)
  end,
  out_of_saplings = function() return "Out of saplings: add some, or wait until the leaves drop them." end,
}

-- The sentence for a status code; unknown codes show their code (a newer writer must not break the screen).
function M.statusText(code, detail)
  local f = STATUS_TEXT[code]
  if not f then
    return "Status: " .. scalar(code)
  end
  return f(detail or {})
end

function M.noticeText(code, detail)
  local f = NOTICE_TEXT[code]
  if not f then
    return "Notice: " .. scalar(code)
  end
  return f(detail or {})
end

-- Board data ---------------------------------------------------------------------------------------------------------

local function noticeCodes(notices)
  local seen, list = {}, {}
  for _, code in ipairs(M.NOTICE_CODES) do
    if notices[code] ~= nil then
      list[#list + 1] = code
      seen[code] = true
    end
  end
  local rest = {}
  for code in pairs(notices) do
    if not seen[code] then
      rest[#rest + 1] = code
    end
  end
  table.sort(rest)
  for _, code in ipairs(rest) do
    list[#list + 1] = code
  end
  return list
end

-- Screen states share ui_lib's badge and palette (M.STATE_OF; unlisted codes use "error").
local STATE_ROLE = { ok = "good", busy = "active", wait = "active", error = "bad", off = "hint" }

-- The one place that decides what a view reports, for the screen and the broadcast alike: the status record (no record
-- yet: waiting; waiting with no species: the first-run sapling help), its state (unlisted codes are "error") and its
-- sentence. `fresh` is true when there was no usable status record (nil, or not a table as in an old save's `false`).
function M.effectiveStatus(view)
  local st = view.status
  local fresh = type(st) ~= "table"
  if fresh then
    st = { code = "waiting" }
  end
  if st.code == "waiting" and not view.species then
    st = { code = "out_of_saplings", detail = { first = true } }
  end
  local code = st.code
  return {
    code = code, detail = st.detail, fresh = fresh,
    state = M.STATE_OF[code] or "error",
    text = M.statusText(code, st.detail),
  }
end

function M.model(view)
  local size = view.size or 1
  local title = view.species and (name(view.species) .. " " .. size .. "x" .. size) or "tree_farm"
  local st = M.effectiveStatus(view)
  local state = st.state
  local fuel = view.fuel ~= nil and tostring(view.fuel) or "?"
  if view.floor and fuel ~= "unlimited" then
    fuel = fuel .. " (floor " .. view.floor .. ")"
  end
  local rows = { { "Phase", view.phase or "-" }, { "Fuel", fuel } }
  if view.pose then
    rows[#rows + 1] = { "Pose", view.pose }
  end
  rows[#rows + 1] = { "Saplings", view.saplings or 0 }
  rows[#rows + 1] = { "Trees", view.trees or 0 }
  rows[#rows + 1] = { "Poll", tostring(view.pollSeconds or 30) .. " s" }
  if type(view.furnace) == "table" then -- charcoal mode only: main leaves view.furnace nil in logs mode
    -- compact (text.number: 12.3k, 1.2M) so the row fits the 30 columns beside the label at width 39
    rows[#rows + 1] = { "Furnace", text.number(view.furnace.logs) .. " logs in, " .. text.number(view.furnace.charcoal)
      .. " charcoal out" }
  end
  local notices = {}
  for _, code in ipairs(noticeCodes(view.notices or {})) do
    notices[#notices + 1] = { text = M.noticeText(code, view.notices[code]) }
  end
  local hints = #notices > 0 and "tree_farm status" or false
  -- A waiting pair request is the first notice; main adds the Allow / Deny buttons.
  if view.pair then
    -- FIRST, unlike on boards without a notice panel: a noticePanel keeps notices from the front (and reserves rows
    -- for the first one), while the other boards' fitNotices keep from the end and so take the pair notice last.
    table.insert(notices, 1, { heading = M.MESSAGES.pair_heading, text = pair_prompt.heading(view.pair), role = "focus" })
  end
  return {
    title = title, state = state, status = { text = st.text, role = STATE_ROLE[state] },
    rows = rows, notices = notices, noticePanel = { heading = M.MESSAGES.notices_heading, empty = M.MESSAGES.none },
    hints = hints,
  }
end

-- Presence ----------------------------------------------------------------------------------------------------------

-- The patch for net_lib.presence comes from M.effectiveStatus (the same state and sentence as the screen) and the
-- notices. No status record yet with a species reports ok / idle; a malformed code reports code "unknown".
function M.presenceStatus(state, extra)
  local message = require("net_lib.message") -- the screen also runs on installations without net_lib
  local st = M.effectiveStatus(state)
  local code = st.code
  if st.fresh and code == "waiting" then
    code = "idle"
  elseif not message.isName(code) then
    code = "unknown"
  end
  local level, text = st.state, st.text
  if code == "paused" then
    code = "stopped" -- net_lib's shared code for a machine stopped on purpose (route_turtle does the same)
  end
  local notices = {}
  for _, noticeCode in ipairs(noticeCodes(state.notices or {})) do
    if #notices >= MAX_PRESENCE_NOTICES then
      break
    end
    notices[#notices + 1] = { heading = M.NOTICE_HEADING[noticeCode] or tostring(noticeCode), role = "active" }
  end
  local values = {}
  if extra and type(extra.fuel) == "number" then
    values[#values + 1] = { label = "Fuel", value = extra.fuel }
  end
  if type(state.furnace) == "table" and type(state.furnace.charcoal) == "number" then
    values[#values + 1] = { label = "Charcoal", value = state.furnace.charcoal }
  end
  return { state = level, code = code, text = text, notices = notices, values = values }
end

return M
