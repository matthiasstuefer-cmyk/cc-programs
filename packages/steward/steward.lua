-- program: steward
-- target: computer
-- usage: steward [install [force] | update | setup]
-- requires: a modem for pockets and vault; the AI relay for answers

local PROGRAM, STARTUP_MARK = "steward", "-- steward startup"
local command, option = ...

-- A damaged install must be able to update before any library is required.
local function installer(...)
  if fs.exists("/install.lua") then
    shell.run("/install.lua", ...)
  elseif ... ~= "check" then
    print("No installer here; get it with: wget run https://raw.githubusercontent.com/Shakpie/cc-programs/main/install.lua")
  end
end

if command == "update" then
  installer(PROGRAM)
  return
end

if not pcall(require, "ui_lib.app") then
  print("ui_lib is missing: run `install steward` once more")
  return
end
local app = require("ui_lib.app")
if command == "install" then
  app.installStartup(STARTUP_MARK, PROGRAM, option == "force", { path = "/startup.lua" })
  return
end
if command ~= nil and command ~= "setup" then
  print("Usage: steward [install [force] | update | setup]")
  return
end
for _, lib in ipairs({ { "net_lib", "net_lib.presence" }, { "ai_lib", "ai_lib.client" } }) do
  if not pcall(require, lib[2]) then
    print(lib[1] .. " is missing: run `install steward` once more")
    return
  end
end

local board = require("ui_lib.board")
local widgets = require("ui_lib.widgets")
local presence = require("net_lib.presence")
local watcher = require("net_lib.watch")
local ai = require("ai_lib.client")
local websocket = require("ai_lib.transport_ws")
local config = require("steward.config")
local convo = require("steward.convo")
local pocket = require("steward.pocket_proto")
local service = require("steward.service")
local tools = require("steward.tools")
local vaultClient = require("steward.vault_client")
local screen = require("steward.screen")

local target = term.current()
local ui = widgets.new(target)
local p = presence.new({ program = PROGRAM, modems = "all" })
local b = board.new({ title = "Steward", term = target, presence = p })
local updateLines = app.updateLines(installer, PROGRAM)

local function loadConfig()
  local cfg, reason = config.load()
  if reason == "newer" then
    app.fail("Cannot load steward config", "This file needs a newer steward.", "Run steward update.")
  end
  if not cfg and reason ~= "missing" and command ~= "setup" then
    app.fail("Cannot load steward config", reason, "Run steward setup to enter the relay settings.")
  end
  if cfg and command ~= "setup" then return cfg end
  local url, token, skip = screen.setup(ui)
  cfg = cfg or { v = config.V, pockets = {} }
  if not url and not skip then return cfg end
  cfg.url, cfg.token = url, token
  local ok, why = config.save(cfg)
  if not ok then app.fail("Cannot save steward config", why) end
  return cfg
end

local function sendPocket(sender, reply)
  rednet.send(sender, reply, pocket.PROTOCOL)
end

local function servePockets(svc, view, cfg, savePairing)
  local work

  local function offerPair(sender, request)
    local pendingPair = view:pendingPair()
    local reply = { v = pocket.V, kind = "reply", id = request.id, ok = true }
    for _, id in ipairs(config.pocketIds(cfg)) do
      if id == sender then
        sendPocket(sender, reply)
        return
      end
    end
    if pendingPair and pendingPair.sender == sender and pendingPair.id == request.id then return end
    if pendingPair or #cfg.pockets >= pocket.MAX_POCKETS then
      reply.kind, reply.ok = "refused", nil
      reply.reason = pendingPair and "pair request pending" or "pocket list full"
      sendPocket(sender, reply)
      return
    end
    view:offerPair(sender, request.id, function(allow)
      if allow then
        reply.ok, reply.reason = savePairing("pockets", config.pocketsWith(cfg, sender, nil))
      else
        reply.kind, reply.ok, reply.reason = "refused", nil, "pair denied"
      end
      sendPocket(sender, reply)
    end)
  end

  -- Inspect requests before reserving the single worker. While it waits on the
  -- relay or vault, the listener still answers competing asks and takes pair requests.
  local function listen()
    while true do
      local sender, msg = rednet.receive(pocket.PROTOCOL)
      local request, reason, id = pocket.authorize(sender, msg, config.pocketIds(cfg))
      if not request then
        if id then sendPocket(sender, { v = pocket.V, kind = "refused", id = id, reason = reason }) end
      elseif request.kind == "pair" then
        offerPair(sender, request)
      elseif work then
        sendPocket(sender, { v = pocket.V, kind = "busy", id = request.id, reason = "busy" })
      else
        work = { sender = sender, request = request }
      end
    end
  end

  local function respond()
    while true do
      os.pullEvent("rednet_message")
      -- parallel dispatches each event to the listener first.
      if work then
        local sender = work.sender
        local reply = svc:handlePocket(sender, work.request, config.pocketIds(cfg), function(progress)
          sendPocket(sender, progress)
        end)
        work = nil
        if reply then sendPocket(sender, reply) end
      end
    end
  end

  rednet.host(pocket.PROTOCOL, PROGRAM .. "-" .. os.getComputerID())
  parallel.waitForAny(listen, respond)
end

local function main()
  local cfg = loadConfig()

  local function savePairing(key, value)
    local candidate = {}
    for k, v in pairs(cfg) do candidate[k] = v end
    candidate[key] = value
    local saved, reason = config.save(candidate)
    if saved then cfg[key] = value end
    return saved, reason
  end

  local view
  local function refresh() if view then view:refresh() end end
  local watch = watcher.new({ modems = "all", onChange = refresh })
  local vault = vaultClient.new({ id = cfg.vault })
  local conversations = convo.new()
  local toolList = tools.build({
    watch = watch, vault = vault, stationFor = function(pocketId) return config.stationFor(cfg, pocketId) end,
  })
  local transport, client
  if cfg.url and http and type(http.websocket) == "function" then
    transport = websocket.new({ url = cfg.url, token = cfg.token })
    client = ai.new({ transport = transport, tools = toolList, timeout = pocket.ASK_TIMEOUT })
  else
    client = { ask = function() return { ok = false, reason = "offline" } end }
  end
  local svc = service.new({
    client = client, tools = toolList, convo = conversations, vault = vault, model = cfg.model,
    onAskState = function(asker, result)
      if result and transport then transport.close() end
      view:askState(asker, result)
    end,
  })
  view = screen.new({
    board = b, widgets = ui, presence = p, service = svc, watch = watch, cfg = cfg,
    onlineModem = rednet.isOpen, updateLines = updateLines, aiAvailable = transport ~= nil,
    stations = function() return vault:stations() end,
    setStation = function(pocketId, station)
      return savePairing("pockets", config.pocketsWith(cfg, pocketId, station))
    end,
    pairVault = function(id)
      local candidate = vaultClient.new({ id = id })
      local paired, reason = candidate:pair()
      if not paired then return false, reason end
      local saved, why = savePairing("vault", id)
      if saved then vault.id = id end
      return saved, why
    end,
  })

  local function upkeep()
    while true do
      local event, a, msg, protocol = os.pullEvent()
      view:pendingPair()
      if view.inModal and (event == "timer" or event == "rednet_message" or event == "peripheral") then
        -- The board normally forwards these events. Keep presence responsive while its callback waits.
        pcall(p.handle, p, event, a, msg, protocol)
      end
      if event == "timer" then
        conversations:sweep()
      elseif event == "peripheral" or event == "peripheral_detach" then
        view:refresh()
      end
    end
  end

  local ok, err = pcall(function()
    watch:start()
    view:bind()
    p:start()
    parallel.waitForAny(function() b:loop() end, function() watch:run() end, function()
      servePockets(svc, view, cfg, savePairing)
    end, upkeep)
  end)
  watch:stop()
  if transport then transport.close() end
  rednet.unhost(pocket.PROTOCOL)
  target.setCursorBlink(false)
  if not ok then error(err, 0) end
end

app.run(PROGRAM, main, { board = b, startupMark = STARTUP_MARK })
