local conversation = require("steward.convo")
local chatText = require("steward.chat_text")
local pocket = require("steward.pocket_proto")

local M = {}
local Service = {}
Service.__index = Service
local offerSequence = 0

-- onAskState(asker, result) is optional. A nil result marks the start of an accepted ask.
function M.new(opts)
  return setmetatable({
    client = opts.client, tools = opts.tools, convo = opts.convo, vault = opts.vault,
    model = opts.model, onAskState = opts.onAskState, clock = opts.clock or os.clock,
    busy = false, offers = {}, issued = {},
  }, Service)
end

local function dropOffer(self, asker, offer)
  for _, proposal in ipairs(offer.proposals) do self.issued[proposal] = nil end
  self.offers[asker] = nil
end

local function sweepOffers(self, now)
  for asker, offer in pairs(self.offers) do
    if now >= offer.expires then dropOffer(self, asker, offer) end
  end
end

-- Returns the prepared proposals and the reasons for the ones that were dropped.
local function prepareOffers(self, asker, proposals)
  local preparedList, dropped = {}, {}
  local offer = { expires = self.clock() + conversation.IDLE_SECONDS, proposals = {} }
  for _, proposal in ipairs(proposals or {}) do
    local prepared, name, target, stationName = self.tools.prepareProposal(proposal, asker)
    if prepared then
      preparedList[#preparedList + 1] = prepared
      offer.proposals[#offer.proposals + 1] = prepared
      self.issued[prepared] = {
        tool = prepared.tool, key = prepared.args.key, count = prepared.args.count, name = name, station = target, stationName = stationName,
      }
    elseif type(name) == "string" and proposal.tool ~= "craft" then
      dropped[#dropped + 1] = name
    end
  end
  if #offer.proposals > 0 then self.offers[asker] = offer end
  return preparedList, dropped
end

-- An asker is a stable local key (e.g. "keyboard") or the pocket's numeric computer id.
-- Options may supply context, model and an onProgress(text) callback for this ask.
function Service:ask(asker, question, opts)
  if self.busy then return { ok = false, reason = "busy" } end
  if asker == nil or not pocket.isQuestion(question) then return { ok = false, reason = "invalid question" } end
  opts = opts or {}
  self.busy = true
  local ok, result = pcall(function()
    if self.onAskState then self.onAskState(asker) end
    sweepOffers(self, self.clock())
    local old = self.offers[asker]
    if old then dropOffer(self, asker, old) end
    self.tools.beginAsk(asker)
    local answer = self.client:ask(question, {
      history = self.convo:history(asker), context = opts.context,
      model = opts.model or self.model, onProgress = opts.onProgress,
    })
    if answer.ok then
      self.convo:add(asker, question, answer.rawText or answer.text)
      local dropped
      answer.proposals, dropped = prepareOffers(self, asker, answer.proposals)
      -- A proposal that cannot be offered says why, after the answer.
      for _, reason in ipairs(dropped) do answer.text = answer.text .. "\n" .. reason end
    elseif answer.reason == "closed" then
      answer.reason = "offline"
    end
    return answer
  end)
  self.busy = false
  if not ok then
    if result == "Terminated" then error(result, 0) end
    result = { ok = false, reason = "error" }
  end
  if self.onAskState then self.onAskState(asker, result) end
  return result
end

local function craftReply(made, reason, name)
  if made > 0 then
    return { ok = true, made = made, reason = reason, text = ("Started %d %s"):format(made, name) }
  end
  reason = reason or "Nothing started"
  return { ok = false, made = 0, reason = reason, text = reason }
end

local TIMEOUT_TEXT = "Vault reply timed out: it may have started."

-- Every move reply text is clipped to what a pocket status can carry.
local function moveReply(tool, ok, made, text, queued)
  text = type(text) == "string" and text:sub(1, pocket.MAX_STATUS) or text
  return { ok = ok, made = made, tool = tool, text = text, queued = queued }
end

local function uncertainReply(tool)
  return { ok = false, reason = "timeout", uncertain = true, tool = tool, text = TIMEOUT_TEXT }
end

local function knownText(reason, known)
  if known and #known > 0 then reason = reason .. ". Stations: " .. table.concat(known, ", ") end
  return reason
end

local function confirmMove(self, issued)
  local tool = issued.tool
  if tool == "keep" then
    local ok, ran, reason, known = pcall(self.vault.keep, self.vault, issued.station, issued.key, issued.count)
    if not ok then
      if ran == "Terminated" then error(ran, 0) end
      return moveReply(tool, false, nil, "error")
    end
    if ran == nil and reason == "timeout" then return uncertainReply(tool) end
    if ran then
      local text = issued.count == 0 and ("Stopped keeping %s in %s"):format(issued.name, issued.stationName)
        or ("Keeping %d %s in %s"):format(issued.count, issued.name, issued.stationName)
      return moveReply(tool, true, nil, text)
    end
    return moveReply(tool, false, nil, knownText(reason or "Nothing changed", known))
  end
  local ok, result, reason, known = pcall(self.vault.deliver, self.vault, issued.key, issued.count, issued.station)
  if not ok then
    if result == "Terminated" then error(result, 0) end
    return moveReply(tool, false, 0, "error")
  end
  if result == nil then
    if reason == "timeout" then return uncertainReply(tool) end
    return moveReply(tool, false, 0, knownText(reason or "Nothing moved", known))
  end
  local lines = chatText.moveLines(result, issued.name)
  return moveReply(tool, result.moved > 0 or result.queued, result.moved, table.concat(lines, "\n"),
    result.queued or nil)
end

-- Confirmation consumes the exact offer returned by ask, even if the vault times out.
function Service:confirm(proposal)
  sweepOffers(self, self.clock())
  local issued = self.issued[proposal]
  if not issued then return craftReply(0, "no pending proposal") end
  self.issued[proposal] = nil
  if not self.vault then return craftReply(0, "not paired") end
  if issued.tool ~= "craft" then return confirmMove(self, issued) end
  local craft = issued
  local ok, made, reason = pcall(self.vault.craft, self.vault, craft.key, craft.count)
  if not ok then
    if made == "Terminated" then error(made, 0) end
    return craftReply(0, "error")
  end
  if made == nil and reason == "timeout" then
    return { ok = false, reason = reason, uncertain = true, text = "Vault reply timed out." }
  end
  return craftReply(made, reason, craft.name)
end

local function packet(kind, id, fields)
  fields.v, fields.kind, fields.id = pocket.V, kind, id
  return fields
end

local function status(text)
  return text:sub(1, pocket.MAX_STATUS)
end

-- One rednet request. The host can run yielding asks and confirmations in its event
-- loop, then send the response to sender. A pair request is returned for the host's UI.
function Service:handlePocket(sender, msg, pockets, onProgress)
  local request, reason, id = pocket.authorize(sender, msg, pockets)
  if not request then
    if id then return packet("refused", id, { reason = reason }) end
    return nil
  end
  id = request.id
  if request.kind == "pair" then return nil, request end
  sweepOffers(self, self.clock())
  local offer = self.offers[sender]
  if request.kind == "confirm" then
    local proposal = offer and offer.requestId == request.askId and offer.id == request.offerId
      and offer.proposals[request.index]
    if not proposal or not self.issued[proposal] then
      return packet("refused", id, { reason = "no pending proposal" })
    end
    return packet("reply", id, self:confirm(proposal))
  end
  if offer and offer.requestId == id then return packet("refused", id, { reason = "duplicate ask" }) end

  local opts = {}
  if onProgress then
    opts.onProgress = function(text) onProgress(packet("progress", id, { text = status(text) })) end
  end
  local result = self:ask(sender, request.text, opts)
  if result.reason == "busy" then return packet("busy", id, { reason = "busy" }) end
  if not result.ok then return packet("refused", id, { reason = status(result.reason or "error") }) end
  offer = self.offers[sender]
  if offer then
    offerSequence = offerSequence + 1
    offer.id = ("%d-%.0f-%d"):format(os.getComputerID(), os.epoch("utc"), offerSequence)
    offer.requestId = id
  end
  local reply = pocket.validateResponse(packet("answer", id, {
    text = result.text, proposals = result.proposals, offerId = offer and offer.id,
  }), "ask")
  if not reply then
    if offer then dropOffer(self, sender, offer) end
    return packet("refused", id, { reason = "invalid answer" })
  end
  return reply
end

return M
