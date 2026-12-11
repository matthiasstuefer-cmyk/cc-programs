local config = require("steward.config")
local pocket = require("steward.pocket_proto")
local text = require("ui_lib.text")
local chatText = require("steward.chat_text")

local M = {}
local Screen = {}
Screen.__index = Screen

local SETUP_HINT = "Run steward setup to connect the AI"

local NO_STATION = "No delivery station: set one with S"

local STATUS = {
  idle = { state = "ok", text = "Idle" },
  thinking = { state = "busy", text = "Thinking" },
  ai_offline = { state = "wait", text = "AI offline" },
  no_vault = { state = "wait", text = "No vault" },
}

function M.setup(ui)
  local choice = ui:menu("Steward setup", { "Connect AI", "Skip (no AI)" })
  local answers
  if choice == 1 then
    answers = ui:steps("Steward setup", {
      { text = "Relay URL (wss:// for remote relays)", prompt = {
        maxLength = config.MAX_RELAY_URL,
        validate = function(value)
          return config.isRelayUrl(value), "Use wss://. Plain ws:// is for loopback only."
        end,
      } },
      { text = "Game token", prompt = {
        maxLength = config.MAX_GAME_TOKEN,
        validate = function(value)
          return config.isGameToken(value), "Enter the token without spaces."
        end,
      } },
    })
  end
  ui:clear()
  if answers then return answers[1], answers[2] end
  if choice == 2 then return nil, nil, true end
end

function M.new(opts)
  return setmetatable({
    board = opts.board, widgets = opts.widgets, presence = opts.presence, service = opts.service,
    watch = opts.watch, cfg = opts.cfg, onlineModem = opts.onlineModem, pairVault = opts.pairVault,
    stations = opts.stations, setStation = opts.setStation,
    updateLines = opts.updateLines or {}, ai = opts.aiAvailable == false and "Offline" or "Not checked",
  }, Screen)
end

function Screen:refresh()
  local pending, modem, vault = self.pending, self.onlineModem(), self.cfg.vault
  local code = self.thinking and "thinking" or self.ai == "Offline" and "ai_offline"
    or ((not vault or not modem) and "no_vault" or "idle")
  local status = STATUS[code]
  local notices, buttons = {}, { { label = "Ask", fn = function() self:ask() end } }
  for _, line in ipairs(self.updateLines) do
    notices[#notices + 1] = { heading = line, role = "active" }
  end
  if not modem then
    notices[#notices + 1] = {
      heading = "No modem", role = "hint",
      text = self.cfg.url and "Local chat only." or "Attach a modem to discover machines.",
    }
  end
  if not self.cfg.url then
    notices[#notices + 1] = { heading = SETUP_HINT, role = "hint" }
  end
  for _, entry in ipairs(self.cfg.pockets or {}) do
    if not entry.station then
      notices[#notices + 1] = { heading = NO_STATION, role = "hint" }
      break
    end
  end
  if pending then
    notices[#notices + 1] = { heading = pending.title, role = "active" }
    buttons[#buttons + 1] = { label = "Review", fn = function() self:reviewPair() end }
  end
  self.board:set({
    state = status.state, action = status.text,
    rows = {
      { label = "AI", value = self.thinking and "Thinking" or self.ai },
      { label = "Vault", value = vault and ("Paired #%d"):format(vault) or "Not paired" },
      { label = "Machines", value = #self.watch:peers() },
    },
    notices = notices, buttons = buttons, hints = pending and "P pair pocket" or false,
  })
  self.presence:set({ state = status.state, code = code, text = status.text })
end

function Screen:bind()
  local b = self.board
  b:onKey(keys.enter, function() self:ask() end, "Enter ask")
  b:onKey(keys.numPadEnter, function() self:ask() end)
  b:onKey("p", function() self:reviewPair() end)
  if self.stations and self.setStation then b:onKey("s", function() self:pocketStations() end, "S pocket stations") end
  if self.pairVault then b:onKey("v", function() self:requestVault() end, "V pair vault") end
  b:onKey("q", function() error("Terminated", 0) end, "Q quit")
  b:set({ log = { empty = "Answers appear here." } })
  self:refresh()
end

function Screen:askState(asker, result)
  self.thinking = result == nil
  if result then
    if result.ok then
      self.ai = "Online"
    elseif result.reason == "offline" or result.reason == "timeout" then
      self.ai = "Offline"
    end
  end
  self:refresh()
  if self.thinking and asker == "keyboard" then self.board:redraw() end
end

-- Board callbacks suspend its event loop while a widget owns the terminal.
function Screen:modal(fn)
  self.inModal = true
  fn()
  self.inModal = false
  self.board:redraw()
end

function Screen:ask()
  self:modal(function()
    local question = self.widgets:prompt("Ask your base", function(value)
      return pocket.isQuestion(value), "Enter a question."
    end)
    if not question then return end
    local result = self.service:ask("keyboard", question)
    if not result.ok then
      local messages = { chatText.askError(result.reason) }
      if result.reason == "offline" and not self.cfg.url then messages[2] = SETUP_HINT end
      self.widgets:scroll("Steward", messages)
      return
    end
    local answer = chatText.lines(result.text)
    self.board:log(text.clip(answer[1], pocket.MAX_STATUS))
    self.widgets:scroll("Answer", answer)
    for _, proposal in ipairs(result.proposals or {}) do
      if self.widgets:confirm(proposal.summary) then
        local reply = self.service:confirm(proposal)
        self.widgets:scroll(proposal.tool == "craft" and "Craft" or "Steward",
          chatText.replyLines(reply.text, reply.uncertain, proposal.tool))
        if reply.uncertain then return end
      end
    end
  end)
end

function Screen:pendingPair()
  local pending = self.pending
  if pending and os.epoch("utc") >= pending.expires then
    self.pending = nil
    self:refresh()
  end
  return self.pending
end

function Screen:offerPair(sender, id, decide)
  self.pending = {
    sender = sender, id = id, expires = os.epoch("utc") + pocket.PAIR_TIMEOUT * 1000,
    title = ("Pocket #%d wants to pair"):format(sender), decide = decide,
  }
  self:refresh()
end

function Screen:reviewPair()
  local pending = self:pendingPair()
  if not pending then return end
  self:modal(function()
    local choice = self.widgets:menu("Pair pocket", { "Deny", "Allow" }, { lines = { pending.title } })
    if not choice or self:pendingPair() ~= pending then return end
    self.pending = nil
    -- Save and acknowledge the pairing first: the vault lookup and the picker can outlast the pair timeout.
    pending.decide(choice == 2)
    self:refresh()
    if choice == 2 and self.stations and self.setStation and self:isPaired(pending.sender) then
      -- The vault never blocks pairing: without usable stations the pocket stays paired with none.
      local rows = self.stations()
      if rows then
        self:pickStation(rows, function(station)
          local ok, reason = self.setStation(pending.sender, station)
          if not ok then self.widgets:scroll("Delivery station", { "Cannot save: " .. tostring(reason) }) end
        end)
      end
      self:refresh()
    end
  end)
end

function Screen:isPaired(id)
  for _, entry in ipairs(self.cfg.pockets or {}) do
    if entry.id == id then return true end
  end
  return false
end

-- Menu of the stations a pocket can receive items at (those that do not import), plus "None for now".
-- Calls cb(stationId), or cb(nil) for "None for now", and returns true; Tab leaves without calling cb. With no fitting station it shows no
-- menu, never calls cb and returns false, unless allowNone (the pocket has a station to clear) keeps "None for now".
function Screen:pickStation(rows, cb, title, allowNone)
  local eligible, names = {}, {}
  for _, row in ipairs(rows) do
    if row.imports == false then
      eligible[#eligible + 1] = row
      names[#names + 1] = row.name
    end
  end
  if #eligible == 0 and not allowNone then return false end
  names[#names + 1] = "None for now"
  local choice = self.widgets:menu(title or "Delivery station", names)
  if choice then cb(eligible[choice] and eligible[choice].id or nil) end
  return true
end

-- Key S: list the paired pockets with their stations and change one.
function Screen:pocketStations()
  self:modal(function()
    local pockets = self.cfg.pockets or {}
    if #pockets == 0 then
      self.widgets:scroll("Pocket stations", { "No paired pockets." })
      return
    end
    local rows, why = self.stations()
    if not rows then
      self.widgets:scroll("Pocket stations", { "Cannot reach the vault (" .. tostring(why or "refused") .. ")." })
      return
    end
    local names = {}
    for _, row in ipairs(rows) do names[row.id] = row.name end
    local items = {}
    for i, entry in ipairs(pockets) do
      local station = entry.station and (names[entry.station] or ("#" .. entry.station)) or "none"
      items[i] = ("Pocket #%d: %s"):format(entry.id, station)
    end
    local choice = self.widgets:menu("Pocket stations", items)
    if not choice then return end
    local id = pockets[choice].id
    local shown = self:pickStation(rows, function(station)
      -- Only a made choice saves; "None for now" clears, Tab leaves the station as it was.
      local ok, reason = self.setStation(id, station)
      if not ok then self.widgets:scroll("Pocket stations", { "Cannot save: " .. tostring(reason) }) end
    end, ("Station for pocket #%d"):format(id), pockets[choice].station ~= nil)
    if not shown then
      self.widgets:scroll("Pocket stations", { "No station here accepts deliveries." })
      return
    end
    self:refresh()
  end)
end

function Screen:requestVault()
  self:modal(function()
    if not self.onlineModem() then
      self.widgets:scroll("Pair vault", { "No modem. Attach a modem to pair." })
      return
    end
    local value = self.widgets:prompt("Vault computer ID", function(input)
      return input:match("^%d+$") and pocket.isComputerId(tonumber(input)), "Enter a computer ID."
    end)
    if not value then return end
    self.widgets:clear()
    self.widgets:header("Pair vault", "wait")
    self.widgets:message({ "Allow pairing on the vault computer." })
    local ok, reason = self.pairVault(tonumber(value))
    self:refresh()
    self.widgets:scroll("Pair vault", { ok and "Vault paired" or ("Pairing failed: " .. (reason or "refused")) })
  end)
end

return M
