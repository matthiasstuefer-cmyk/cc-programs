-- program: steward_pocket
-- target: pocket
-- usage: steward_pocket [pair | update]
-- requires: a modem to contact the steward

local PACKAGE, PROGRAM = "steward", "steward_pocket"
local command, extra = ...

local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

if extra ~= nil or (command ~= nil and command ~= "pair" and command ~= "update") then
  print("Usage: steward_pocket [pair | update]")
  return
end
if command == "update" then
  installer(PACKAGE)
  return
end

for _, lib in ipairs({ { "ui_lib", "ui_lib.app" }, { "net_lib", "net_lib.presence" } }) do
  if not pcall(require, lib[2]) then
    print(lib[1] .. " is missing: run `install steward` once more")
    return
  end
end

local app = require("ui_lib.app")
local widgets = require("ui_lib.widgets")
local text = require("ui_lib.text")
local presence = require("net_lib.presence")
local proto = require("steward.pocket_proto")
local vaultProto = require("steward.vault_proto")
local chatText = require("steward.chat_text")

local ASK_REPLY_MARGIN, CRAFT_TIMEOUT = 10, vaultProto.WAIT_TIMEOUT + 5
local sequence = 0

local function requestId()
  sequence = sequence + 1
  return ("%d-%.0f-%d"):format(os.getComputerID(), os.epoch("utc"), sequence)
end

local function showWait(ui, title, state, message)
  ui:clear()
  ui:header(title, state)
  ui:message(chatText.lines(message))
end

local function discover(ui)
  showWait(ui, "Steward", "wait", "Looking for a steward...")
  local found, seen = {}, {}
  for _, id in ipairs({ rednet.lookup(proto.PROTOCOL) }) do
    if proto.isComputerId(id) and id ~= os.getComputerID() and not seen[id] then
      found[#found + 1], seen[id] = id, true
    end
  end
  if #found < 2 then return found[1] end
  table.sort(found)
  local names = {}
  for i, id in ipairs(found) do names[i] = ("Steward #%d"):format(id) end
  local choice = ui:menu("Choose steward", names)
  if choice then return found[choice] end
  return nil, "cancelled"
end

local function exchange(host, request, timeout, onProgress)
  local deadline = os.epoch("utc") + timeout * 1000
  request.v = proto.V
  if not rednet.send(host, request, proto.PROTOCOL) then return nil, "no_modem" end
  while true do
    local remaining = (deadline - os.epoch("utc")) / 1000
    if remaining <= 0 then return nil, "timeout" end
    -- rednet's receive timeout counts game ticks. Wake periodically to check UTC.
    local sender, msg, protocol = rednet.receive(proto.PROTOCOL, math.min(remaining, 0.25))
    if os.epoch("utc") >= deadline then return nil, "timeout" end
    if sender == host and protocol == proto.PROTOCOL and type(msg) == "table" and msg.id == request.id then
      local reply = proto.validateResponse(msg, request.kind)
      if reply then
        if reply.kind ~= "progress" then return reply end
        if onProgress then onProgress(reply.text) end
      end
    end
  end
end

local function requestError(reason)
  if reason == "timeout" then return "The request timed out." end
  return "No modem."
end

local function replyText(reply, fallback)
  if reply.kind == "busy" then return chatText.askError("busy") end
  return reply.text or reply.reason or fallback
end

local function status(p, state, code, label)
  p:set({ state = state, code = code, text = label })
end

local function pair(ui, p, host)
  status(p, "wait", "waiting_pair", "Waiting for pairing")
  showWait(ui, "Pair pocket", "wait", ("Allow pairing on Steward #%d."):format(host))
  local reply, why = exchange(host, { kind = "pair", id = requestId() }, proto.PAIR_TIMEOUT)
  if reply and reply.ok then
    status(p, "ok", "idle", "Paired")
    ui:scroll("Pair pocket", { ("Paired with Steward #%d"):format(host) })
  elseif why == "timeout" then
    status(p, "wait", "pair_unconfirmed", "Pairing not confirmed")
    ui:scroll("Pairing not confirmed", { requestError(why) })
  else
    status(p, "wait", "pair_failed", "Pairing failed")
    local message = reply and replyText(reply, "Pairing refused") or requestError(why)
    ui:scroll("Pairing failed", chatText.lines(message))
  end
end

local function offerCrafts(ui, p, host, answer)
  for index, proposal in ipairs(answer.proposals) do
    local craft = proposal.tool == "craft"
    if ui:confirm(proposal.summary) then
      status(p, "busy", "confirming", craft and "Waiting for craft reply" or "Waiting for reply")
      showWait(ui, craft and "Craft" or "Steward", "busy", "Waiting for the steward...")
      local reply, why = exchange(host, {
        kind = "confirm", id = requestId(), askId = answer.id, offerId = answer.offerId, index = index,
      }, CRAFT_TIMEOUT)
      status(p, "ok", "idle", "Ready")
      local lost = why == "timeout"
      local message = reply and replyText(reply, reply.ok and "Done" or "Refused")
        or (lost and "The request timed out: it may have started." or requestError(why))
      local uncertain = not lost and (reply and reply.uncertain)
      ui:scroll(craft and "Craft" or "Steward", chatText.replyLines(message, uncertain, proposal.tool))
      if not reply or uncertain then return end
    end
  end
end

local function ask(ui, p, host, question)
  status(p, "busy", "thinking", "Waiting for answer")
  local function progress(message) showWait(ui, "Steward", "busy", message) end
  progress("Waiting for the steward...")
  local answer, why = exchange(host, { kind = "ask", id = requestId(), text = question },
    proto.ASK_TIMEOUT + ASK_REPLY_MARGIN, progress)
  status(p, "ok", "idle", "Ready")
  if answer and answer.kind == "answer" then
    ui:scroll("Answer", chatText.lines(answer.text))
    offerCrafts(ui, p, host, answer)
  elseif answer and answer.reason == "not paired" then
    ui:scroll("Steward", { "Pocket is not paired.", "Run steward_pocket pair." })
  else
    local message = answer and chatText.askError(answer.reason) or requestError(why)
    ui:scroll("Steward", chatText.lines(message))
  end
end

local target = term.current()
local ui = widgets.new(target)
local updateLines = app.updateLines(installer, PACKAGE)

local function main()
  local p = presence.new({ program = PROGRAM, modems = "wireless" })
  local function session()
    if #updateLines > 0 then
      ui:scroll("Steward update", updateLines)
      updateLines = {}
    end
    if not rednet.isOpen() then
      status(p, "wait", "need_peripheral", "No modem")
      ui:scroll("Steward", { "No modem. Use a pocket with a wireless or ender modem." })
      return
    end
    local host, why = discover(ui)
    if not host then
      if why ~= "cancelled" then
        status(p, "wait", "no_steward", "No steward found")
        ui:scroll("Steward", { "No steward found.", "Check that steward is running and in modem range." })
      end
      return
    end
    if command == "pair" then return pair(ui, p, host) end
    while true do
      status(p, "ok", "idle", "Ready")
      local question = ui:prompt(("Ask Steward #%d"):format(host), function(value)
        return proto.isQuestion(value), "Enter a question."
      end)
      if not question then return end
      ask(ui, p, host, question)
    end
  end

  status(p, "wait", "discovering", "Looking for steward")
  local ok, err = pcall(function()
    p:start()
    parallel.waitForAny(session, function() p:run() end)
  end)
  p:stop()
  target.setCursorBlink(false)
  if not ok then error(err, 0) end
end

app.run(PROGRAM, main, { term = target })
