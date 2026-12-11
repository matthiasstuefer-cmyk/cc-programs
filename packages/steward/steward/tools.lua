local aiMessage = require("ai_lib.message")
local pocket = require("steward.pocket_proto")
local vaultProto = require("steward.vault_proto")
local text = require("ui_lib.text")

local M = {}

local function field(value)
  return value == nil and "-" or text.clean(value)
end

-- Reserve the JSON envelope for a continuation at the largest computer ID.
local PAGE_OVERHEAD = #assert(aiMessage.encode({
  lines = textutils.empty_json_array, nextAfter = pocket.MAX_COMPUTER_ID,
}))

local function machines(watch, after)
  if after ~= nil and not pocket.isComputerId(after) then return { error = "Invalid machine cursor" } end
  local lines, page, bytes, lastId = {}, {}, PAGE_OVERHEAD
  for _, peer in ipairs(watch:peers()) do
    if after == nil or peer.id > after then
      local suffix = peer.gone and " [gone]" or (peer.newer and " [newer protocol]" or "")
      local line = ("#%d %s | %s | %s | %s | %s | since %s%s"):format(
        peer.id, field(peer.label), field(peer.program), field(peer.state), field(peer.code),
        field(peer.text), field(peer.since), suffix)
      bytes = bytes + #assert(aiMessage.encode(line)) + 1 -- The extra byte leaves room for a comma.
      if bytes > aiMessage.MAX_RESULT_BYTES then
        page.nextAfter = lastId
        break
      end
      lines[#lines + 1], lastId = line, peer.id
    end
  end
  page.lines = #lines > 0 and lines or textutils.empty_json_array
  return page
end

local function copyFields(fields)
  local out = {}
  for k, v in pairs(fields) do out[k] = v end
  return out
end

local function copyPeer(peer)
  if not peer then return { error = "Machine not found" } end
  local copy = copyFields(peer)
  for _, name in ipairs({ "values", "notices" }) do
    if peer[name] then
      copy[name] = {}
      for i, row in ipairs(peer[name]) do copy[name][i] = copyFields(row) end
      if #copy[name] == 0 then copy[name] = textutils.empty_json_array end
    end
  end
  if peer.commands then
    copy.commands = {}
    for i, name in ipairs(peer.commands) do copy.commands[i] = name end
    if #copy.commands == 0 then copy.commands = textutils.empty_json_array end
  end
  return copy
end

local function machine(watch, name)
  local id = name:match("^#(%d+)$")
  if id then return copyPeer(watch:get(tonumber(id))) end
  local match
  name = name:lower()
  for _, peer in ipairs(watch:peers()) do
    if (peer.label or ""):lower() == name or (peer.program or ""):lower() == name then
      if match then return { error = "Multiple machines match; use #id" } end
      match = peer
    end
  end
  return copyPeer(match)
end

local function readItems(vault, method, query)
  if not vault then return nil, "not paired" end
  return vault[method](vault, query)
end

local function rowsOrError(rows, reason)
  if not rows then return { error = reason or "Vault unavailable" } end
  if #rows == 0 then return textutils.empty_json_array end
  return rows
end

local function schema(properties, required)
  return { type = "object", properties = properties, required = required }
end

M.NO_STATION = "This pocket has no delivery station: pick one on the steward"
M.STATION_GONE = "Your delivery station is gone: pick one on the steward"
local EXACT_KEY = "Use an exact key from a previous items result in this ask"
local moveTools = { give = true, push = true, keep = true }

local function stationNames(rows)
  local names = {}
  for i, row in ipairs(rows) do names[i] = row.name end
  return names
end

-- The row whose name matches without case (the vault compares names that way), or nil, { error, stations }.
function M.findStation(rows, name)
  local wanted = name:lower()
  for _, row in ipairs(rows) do
    if row.name:lower() == wanted then return row end
  end
  local names = stationNames(rows)
  return nil, { error = vaultProto.UNKNOWN_STATION .. name, stations = #names > 0 and names or textutils.empty_json_array }
end

function M.unknownText(refusal)
  local text = refusal.error
  if #refusal.stations > 0 then text = text .. ". Stations: " .. table.concat(refusal.stations, ", ") end
  return text
end

-- Keeps the largest prefix of an inventories result whose JSON fits one tool result; sets truncated when rows go.
local function fitInventories(found)
  for _, row in ipairs(found.list) do
    if #row.slots == 0 then row.slots = textutils.empty_json_array end
  end
  local function fits()
    local json = aiMessage.encode(found)
    return json ~= nil and #json <= aiMessage.MAX_RESULT_BYTES
  end
  if #found.list == 0 then
    found.list = textutils.empty_json_array
    return found
  end
  local rows = found.list
  while #rows > 0 and not fits() do
    rows[#rows] = nil
    found.truncated = true
  end
  if #rows == 0 then found.list = textutils.empty_json_array end
  return found
end

function M.build(opts)
  local watch, vault, stationFor = opts.watch, opts.vault, opts.stationFor
  local list, seenKeys, stationLookup = {}, {}, nil

  function list.beginAsk()
    seenKeys, stationLookup = {}, nil
  end

  -- The vault's stations: one lookup per ask (it limits requests per second), shared by the stations tool
  -- and every proposal. A failure is remembered too, so a busy vault is not asked again in the same ask.
  local function stationRows()
    if not stationLookup then
      if not vault then
        stationLookup = { why = "not paired" }
      else
        local rows, why = vault:stations()
        stationLookup = { rows = rows, why = why or "Vault unavailable" }
      end
    end
    return stationLookup.rows, stationLookup.why
  end

  local function checkCraft(args)
    local checked = pocket.craftArgs(args)
    if not checked then return nil, "Craft requires a valid key and a whole count from 1 to 1024" end
    if not seenKeys[checked.key] then return nil, EXACT_KEY end
    return checked
  end

  -- Checked args of a give, push or keep proposal, or nil, reason. The station of a push or keep is
  -- checked against the stations of this ask (one cached lookup), so an unknown name reaches the model in
  -- time; when the vault cannot answer, the check waits for the proposal.
  local function checkMove(tool, args)
    local checked = pocket.proposalArgs(tool, args)
    if not checked then
      if tool == "keep" then return nil, "Keep requires a station name, a valid key and a whole count from 0 to 1024" end
      if tool == "push" then return nil, "Push requires a station name, a valid key and a whole count from 1 to 1024" end
      return nil, "Give requires a valid key and a whole count from 1 to 1024"
    end
    if not seenKeys[checked.key] then return nil, EXACT_KEY end
    local rows = checked.station and stationRows()
    if rows then
      local row, unknown = M.findStation(rows, checked.station)
      if not row then return nil, unknown end
      checked.station = row.name
    end
    return checked
  end

  local function reasonText(reason)
    if type(reason) == "table" and reason.stations then return M.unknownText(reason) end
    return type(reason) == "table" and reason.error or reason
  end

  -- The station row (id and name) a name resolves to, or nil, reason.
  local function resolveStation(name)
    local rows, why = stationRows()
    if not rows then return nil, "Cannot check the station: " .. tostring(why) end
    local row, unknown = M.findStation(rows, name)
    if not row then return nil, M.unknownText(unknown) end
    return row
  end

  -- The station a pocket's give goes to, or nil, reason.
  local function pocketStation(asker)
    local id = stationFor and stationFor(asker)
    if not id then return nil, M.NO_STATION end
    local rows, why = stationRows()
    if not rows then return nil, "Cannot check your delivery station: " .. tostring(why) end
    for _, row in ipairs(rows) do
      if row.id == id then return row end
    end
    return nil, M.STATION_GONE
  end

  -- Returns { tool, args, summary }, name, target, stationName or nil, reason. target is the station id a
  -- give or push sends to and a keep rule belongs to (nil for the terminal), resolved now so a station that
  -- is renamed while the prompt is open cannot redirect the confirmation. asker is "keyboard" or a pocket id.
  function list.prepareProposal(proposal, asker)
    local tool = proposal.tool
    if tool == "craft" then
      local args = checkCraft(proposal.args)
      if not args then return nil end
      local name = text.prettyName(args.key)
      return { tool = "craft", args = args, summary = ("Queue %d %s?"):format(args.count, name) }, name
    end
    if not moveTools[tool] then return nil end
    local args, reason = checkMove(tool, proposal.args)
    if not args then return nil, reasonText(reason) end
    local name = text.prettyName(args.key)
    local summary, row
    if tool == "give" and (asker == nil or asker == "keyboard") then
      summary = ("Give %d %s to the terminal?"):format(args.count, name)
    elseif tool == "give" then
      row, reason = pocketStation(asker)
      if not row then return nil, reason end
      summary = ("Send %d %s to %s?"):format(args.count, name, row.name)
    else
      row, reason = resolveStation(args.station)
      if not row then return nil, reason end
      args.station = row.name
      if tool == "push" then
        summary = ("Send %d %s to %s?"):format(args.count, name, row.name)
      else
        summary = args.count == 0 and ("Stop keeping %s in %s?"):format(name, row.name)
          or ("Keep %d %s in %s?"):format(args.count, name, row.name)
      end
    end
    return { tool = tool, args = args, summary = summary }, name, row and row.id, row and row.name
  end

  local function moveValidator(tool)
    return function(args)
      local checked, reason = checkMove(tool, args)
      if checked then return true end
      return false, reason
    end
  end

  list[1] = {
    name = "machines", description = "List machines and their last known status. If nextAfter is returned, pass it as after for the next page.",
    params = schema({ after = { type = "number", description = "Continuation ID from nextAfter" } }),
    run = function(args) return machines(watch, args.after) end,
  }
  list[2] = {
    name = "machine", description = "Read a machine by its label, program or #id",
    params = schema({ name = { type = "string" } }, { "name" }),
    run = function(args) return machine(watch, args.name) end,
  }
  list[3] = {
    name = "items",
    description = ("Search stored and craftable items by name or id; returns up to %d rows with exact keys, counts and whether a recipe exists. "
      .. "One search per item is enough: if it is not in the result, it is neither stored nor craftable."):format(vaultProto.MAX_ITEMS),
    params = schema({ query = { type = "string" } }),
    run = function(args)
      return rowsOrError(readItems(vault, "items", args.query))
    end,
    onResult = function(rows)
      for _, row in ipairs(rows) do seenKeys[row.key] = true end
    end,
  }
  list[4] = {
    name = "storage_low", description = "List items below their stock target or station demand, with count (stored) and want (target)",
    params = schema({}),
    run = function() return rowsOrError(readItems(vault, "low")) end,
  }
  list[5] = {
    name = "craft", description = "Propose a craft with an exact key from items and a whole count from 1 to 1024",
    params = schema({ key = { type = "string" }, count = { type = "number" } }, { "key", "count" }),
    confirm = true,
    validateProposal = function(args)
      local checked, reason = checkCraft(args)
      return checked ~= nil, reason
    end,
    run = function() return { error = "Crafting requires player confirmation" } end,
  }
  list[6] = {
    name = "give", description = "Propose moving items out of storage to the player: to the terminal on the keyboard, to the delivery station on a pocket. Use an exact key from items and a whole count from 1 to 1024",
    params = schema({ key = { type = "string" }, count = { type = "number" } }, { "key", "count" }),
    confirm = true,
    validateProposal = moveValidator("give"),
    run = function() return { error = "Moving items requires player confirmation" } end,
  }
  list[7] = {
    name = "push", description = "Propose sending items out of storage to a named station (see stations), with an exact key from items and a whole count from 1 to 1024",
    params = schema({ station = { type = "string" }, key = { type = "string" }, count = { type = "number" } },
      { "station", "key", "count" }),
    confirm = true,
    validateProposal = moveValidator("push"),
    run = function() return { error = "Moving items requires player confirmation" } end,
  }
  list[8] = {
    name = "keep", description = "Propose a keep rule: a named station keeps an exact key from items stocked up to a whole count from 1 to 1024; count 0 removes the rule",
    params = schema({ station = { type = "string" }, key = { type = "string" }, count = { type = "number" } },
      { "station", "key", "count" }),
    confirm = true,
    validateProposal = moveValidator("keep"),
    run = function() return { error = "Keep rules require player confirmation" } end,
  }
  list[9] = {
    name = "stations", description = "List the vault's station names (with id and whether it imports items) to use with push and keep",
    params = schema({}),
    run = function()
      local rows, why = stationRows()
      return rowsOrError(rows, why)
    end,
  }
  list[10] = {
    name = "recipe", description = "Show the recipe for an item: what one batch makes, the ingredients needed for count (default 1), how many can be made from storage now (capped true means at least that many), and what is missing for count",
    params = schema({ key = { type = "string" }, count = { type = "number" } }, { "key" }),
    run = function(args)
      if not vaultProto.isKey(args.key) then return { error = "Recipe requires a valid key" } end
      if args.count ~= nil and not (type(args.count) == "number" and args.count >= 1 and args.count <= vaultProto.MAX_COUNT and args.count == math.floor(args.count)) then
        return { error = "Count must be a whole number from 1 to " .. vaultProto.MAX_COUNT }
      end
      if not vault then return { error = "not paired" } end
      local recipe, reason = vault:recipe(args.key, args.count)
      if not recipe then return { error = reason or "Vault unavailable" } end
      for _, name in ipairs({ "ingredients", "missing" }) do
        if recipe[name] and #recipe[name] == 0 then recipe[name] = textutils.empty_json_array end
      end
      return recipe
    end,
    onResult = function(recipe)
      for _, name in ipairs({ "ingredients", "missing" }) do
        for _, row in ipairs(recipe[name] or {}) do seenKeys[row.key] = true end
      end
    end,
  }
  list[11] = {
    name = "inventories", description = "List chests, furnaces and other inventories on the vault's network that are not storage, with their contents; filter narrows by name",
    params = schema({ filter = { type = "string" } }),
    run = function(args)
      if not vault then return { error = "not paired" } end
      local found, reason = vault:inventories(args.filter)
      if not found then return { error = reason or "Vault unavailable" } end
      return fitInventories(found)
    end,
  }
  return list
end

return M
