-- Version 1 of the pocket protocol. Validators return a fresh packet or nil, reason, id.
local vault = require("steward.vault_proto")

local M = {
  PROTOCOL = "steward.v1", V = 1, MAX_ID = 64, MAX_QUESTION = 4096,
  MAX_ANSWER = 65536, MAX_STATUS = 512, MAX_PROPOSALS = 8, MAX_POCKETS = 128,
  MAX_COMPUTER_ID = 2147483647, ASK_TIMEOUT = 90, PAIR_TIMEOUT = 60,
}

local envelope = { v = true, kind = true, id = true }

local function whole(value, min, max)
  return type(value) == "number" and value >= min and value <= max and value == math.floor(value)
end

local function boundedString(value, max)
  return type(value) == "string" and #value <= max
end

local function isId(value)
  return boundedString(value, M.MAX_ID) and value ~= "" and not value:find("[%c%s]")
end

function M.isComputerId(value)
  return whole(value, 0, M.MAX_COMPUTER_ID)
end

function M.isQuestion(value)
  return boundedString(value, M.MAX_QUESTION) and value:find("%S") ~= nil
end

local function isStatus(value)
  return boundedString(value, M.MAX_STATUS)
end

local function onlyFields(value, fields, common)
  for field in pairs(value) do
    if not fields[field] and not (common and common[field]) then return false end
  end
  return true
end

local craftFields = { key = true, count = true }

function M.craftArgs(args)
  if type(args) == "table" and onlyFields(args, craftFields) and vault.isKey(args.key)
    and whole(args.count, 1, vault.MAX_COUNT) then
    return { key = args.key, count = args.count }
  end
end

local pushFields = { station = true, key = true, count = true }

-- Args of a proposal tool, copied; nil when they do not fit the tool. keep allows count 0 (remove the rule).
function M.proposalArgs(tool, args)
  if tool == "craft" or tool == "give" then return M.craftArgs(args) end
  if (tool == "push" or tool == "keep") and type(args) == "table" and onlyFields(args, pushFields)
    and vault.isStationName(args.station) and vault.isKey(args.key)
    and whole(args.count, tool == "keep" and 0 or 1, vault.MAX_COUNT) then
    return { station = args.station, key = args.key, count = args.count }
  end
end

local proposalTools = { craft = true, give = true, push = true, keep = true }
local proposalFields = { tool = true, args = true, summary = true }

local function copyProposals(proposals)
  if type(proposals) ~= "table" then return nil end
  local copy, count, last = {}, 0, 0
  for index, proposal in pairs(proposals) do
    if not whole(index, 1, M.MAX_PROPOSALS) or type(proposal) ~= "table"
      or not proposalTools[proposal.tool] or not onlyFields(proposal, proposalFields)
      or not isStatus(proposal.summary) then return nil end
    local args = M.proposalArgs(proposal.tool, proposal.args)
    if not args then return nil end
    copy[index] = { tool = proposal.tool, args = args, summary = proposal.summary }
    count, last = count + 1, math.max(last, index)
  end
  if count == last then return copy end
end

local function isIndex(value) return whole(value, 1, M.MAX_PROPOSALS) end
local function isOptionalId(value) return value == nil or isId(value) end
local function isAnswer(value) return boundedString(value, M.MAX_ANSWER) end
local function isBoolean(value) return type(value) == "boolean" end
local function isOptionalStatus(value) return value == nil or isStatus(value) end
local function isOptionalMade(value) return value == nil or whole(value, 0, 9007199254740991) end
local function isOptionalUncertain(value) return value == nil or value == true end
local function isOptionalQueued(value) return value == nil or value == true end
local function isOptionalTool(value) return value == nil or proposalTools[value] == true end

local requests = {
  ask = { text = M.isQuestion },
  confirm = { askId = isId, offerId = isId, index = isIndex },
  pair = {},
}
local busy = { reason = isStatus }
local refused = { reason = isStatus }
local responses = {
  ask = {
    progress = { text = isStatus },
    answer = { text = isAnswer, proposals = copyProposals, offerId = isOptionalId },
    busy = busy, refused = refused,
  },
  pair = {
    reply = { ok = isBoolean, text = isOptionalStatus, reason = isOptionalStatus },
    busy = busy, refused = refused,
  },
  confirm = {
    reply = { ok = isBoolean, text = isOptionalStatus, reason = isOptionalStatus,
      made = isOptionalMade, uncertain = isOptionalUncertain, tool = isOptionalTool, queued = isOptionalQueued },
    busy = busy, refused = refused,
  },
}

local function validate(msg, schema)
  if type(msg) ~= "table" then return nil, "invalid packet" end
  if type(msg.v) == "number" and msg.v > M.V then return nil, "newer" end
  if msg.v ~= M.V or not isId(msg.id) then return nil, "invalid packet" end
  local fields = schema and schema[msg.kind]
  if not fields or not onlyFields(msg, fields, envelope) then return nil, "invalid packet", msg.id end
  local copy = { v = M.V, kind = msg.kind, id = msg.id }
  for field, check in pairs(fields) do
    local value = msg[field]
    local valid = check(value)
    if not valid then return nil, "invalid " .. field, msg.id end
    if field == "proposals" then value = valid end
    copy[field] = value
  end
  return copy
end

function M.validateRequest(msg)
  local request, reason, id = validate(msg, requests)
  if request and request.kind == "confirm" and request.id == request.askId then
    return nil, "confirmation must have its own id", request.id
  end
  return request, reason, id
end

function M.validateResponse(msg, requestKind)
  local reply, reason, id = validate(msg, responses[requestKind])
  if reply and reply.kind == "answer" and (#reply.proposals > 0) ~= (reply.offerId ~= nil) then
    return nil, "invalid offerId", reply.id
  end
  if reply and reply.kind == "reply" and requestKind == "confirm" then
    local valid
    local tool = reply.tool or "craft"
    if reply.uncertain then
      valid = not reply.ok and reply.made == nil and reply.reason == "timeout"
    elseif tool == "keep" then
      valid = reply.made == nil
    elseif tool == "craft" then
      if reply.ok then valid = reply.made and reply.made > 0 else valid = reply.made == 0 end
    else
      -- A delivery succeeds with 0 moved only when it queued the items.
      if reply.ok then
        valid = reply.made ~= nil and (reply.made > 0 or reply.queued == true)
      else
        valid = reply.made == 0 and reply.queued == nil
      end
    end
    if not valid then return nil, "invalid craft outcome", reply.id end
  end
  return reply, reason, id
end

-- Pair requests reach the host's approval UI. Only paired senders can ask or confirm.
function M.authorize(sender, msg, pockets)
  if not M.isComputerId(sender) then return nil, "invalid sender" end
  local request, reason, id = M.validateRequest(msg)
  if not request then return nil, reason, id end
  if request.kind == "pair" then return request end
  for _, allowed in ipairs(pockets or {}) do
    if allowed == sender then return request end
  end
  return nil, "not paired", request.id
end

return M
