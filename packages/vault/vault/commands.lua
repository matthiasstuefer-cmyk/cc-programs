-- vault.commands: net_lib commands for the vault (a paired computer sends a name, the vault replies) and the
-- two terminal screens that go with them. A built-in extension, loaded after Stock and Stations.
--
-- Commands: the built-in `restart`, plus every enabled extension's hook `commands() -> { [name] = handler }`
-- (a handler is what net_lib.command takes: label, run, optional confirm, order, available). The tables are
-- merged into one command.new; a name an earlier table already holds is not overridden (the built-in first,
-- then the extensions in vault's order), and at most message.MAX_COMMANDS names are kept.
--
-- `restart` is offered only when startup.lua is the one `vault install` wrote (the reboot needs it to bring
-- the program back). A handler never reboots inside the rednet handler: it sets a flag and replies; this
-- module's task reboots at the next safe point, when the worker is between events and no extension is busy
-- (a craft job, a station move). A restart asked while busy is answered "Busy: restart when idle".
--
-- Pairing is decided at the terminal: a pair request shows the "Pair request" tile (Allow / Deny), and the
-- "Remotes" tile (shown while a computer is paired) lists the paired computers with "Unpair all", which needs
-- a second click. Viewers who opened the terminal with a wireless access card never see either tile and
-- their clicks on those keys do nothing.
local M = {}

M.name = "commands"
M.STARTUP_MARK = "-- vault startup" -- the first line `vault install` writes; vault.lua uses this constant too
M.RESTART_ORDER = 1000

local STARTUP_FILE = "startup.lua"
local PAIR_VIEW = "@pair_remote"
local REMOTES_VIEW = "@remotes"
local BACK = "@remote_back"
local ALLOW = "@pair_allow:"
local DENY = "@pair_deny:"
local UNPAIR = "@unpair_all"
local REMOTE_ID = "@remote_id:"
local LEFT = 1
local PAIR_EVENT = "net_lib_pair" -- queued by net_lib.command when a pair request arrives or ends
local REFRESH_EVENT = "vault_commands_refresh" -- queued when a computer unpaired itself: the worker redraws

M.events = { PAIR_EVENT, REFRESH_EVENT } -- forwarded to vault's worker, which does the terminal work

local api
local cmd -- the net_lib.command object, nil until start succeeds
local presence
local idle, reboot
local restartFlag
local inView = {} -- { [player] = view key } for players looking at one of our views
local armed = {} -- { [player] = true } once Unpair all was clicked in the Remotes view
local shown, pairCount -- the pair request the screens show: { id, expires, n }; n numbers the requests (the Allow / Deny keys)

-- True when startup.lua starts with the mark: the file `vault install` wrote.
function M.startupWritten(path)
  path = path or STARTUP_FILE
  if not fs.exists(path) or fs.isDir(path) then
    return false
  end
  local handle = fs.open(path, "r")
  if not handle then
    return false
  end
  local line = handle.readLine()
  handle.close()
  return line ~= nil and line:gsub("\r$", "") == M.STARTUP_MARK
end

-- Handlers ----------------------------------------------------------------------------------------------

local function requestRestart()
  if not M.startupWritten() then
    return false, "Run vault install first"
  end
  restartFlag = true
  if idle() then
    return true, "Restarting"
  end
  return true, "Busy: restart when idle"
end

local function validHandler(message, name, handler)
  return message.isName(name) and type(handler) == "table" and type(handler.label) == "string"
    and type(handler.run) == "function" and (handler.available == nil or type(handler.available) == "function")
end

-- The merged handler table: restart first, then each extension's names in name order. `tables` is a list of
-- { name = extension name, handlers = table }. Returns handlers, lines (what was left out, for printing).
function M.merge(tables, message)
  local handlers = {
    restart = { label = "Restart", confirm = true, order = M.RESTART_ORDER, available = M.startupWritten, run = requestRestart },
  }
  local count, lines = 1, {}
  for _, entry in ipairs(tables) do
    local names = {}
    for name in pairs(entry.handlers) do names[#names + 1] = tostring(name) end
    table.sort(names)
    for _, name in ipairs(names) do
      local handler = entry.handlers[name]
      if not validHandler(message, name, handler) then
        lines[#lines + 1] = "Extension " .. tostring(entry.name) .. ": command " .. name .. " ignored (not a valid handler)"
      elseif handlers[name] ~= nil then
        lines[#lines + 1] = "Extension " .. tostring(entry.name) .. ": command " .. name .. " ignored (the name is taken)"
      elseif count >= message.MAX_COMMANDS then
        lines[#lines + 1] = "Extension " .. tostring(entry.name) .. ": command " .. name .. " ignored (at most "
          .. message.MAX_COMMANDS .. " commands)"
      else
        handlers[name] = handler
        count = count + 1
      end
    end
  end
  return handlers, lines
end

-- The waiting request and its number; a new request (another computer, or the same one asking again after
-- the old one ended) gets the next number, so a tap meant for an older one never decides it.
local function waiting()
  local pending = cmd:pending()
  if not pending then
    shown = nil
    return nil
  end
  if not shown or shown.id ~= pending.id or shown.expires ~= pending.expires then
    pairCount = pairCount + 1
    shown = { id = pending.id, expires = pending.expires, n = pairCount }
  end
  return pending, tostring(shown.n)
end

-- Start and run -----------------------------------------------------------------------------------------

-- Builds the command object. opts: api, tables (see merge), presence (optional), idle() -> bool (a safe point
-- to reboot), reboot(), print (default print), command (the net_lib.command module; tests), message.
-- Returns true, or false and a line to print (false with nothing when net_lib.command is not installed
-- is reported as that line).
function M.start(opts)
  api, presence, idle, reboot = opts.api, opts.presence, opts.idle, opts.reboot
  cmd, restartFlag, inView, armed, shown, pairCount = nil, false, {}, {}, nil, 0
  local say = opts.print or print
  local command, message = opts.command, opts.message
  if not command then
    local ok, mod = pcall(require, "net_lib.command")
    if not ok then
      return false, "net_lib is missing: run `install vault` once more (remote commands are off)"
    end
    command = mod
  end
  if not message then
    local ok, mod = pcall(require, "net_lib.message")
    if not ok then
      return false, "net_lib is missing: run `install vault` once more (remote commands are off)"
    end
    message = mod
  end
  local handlers, lines = M.merge(opts.tables or {}, message)
  for _, line in ipairs(lines) do
    say(line)
  end
  local made, object = pcall(command.new, {
    handlers = handlers,
    presence = presence,
    onUnpair = function()
      -- The Remotes tile depends on the list; the worker redraws (never terminal calls in the rednet handler).
      os.queueEvent(REFRESH_EVENT)
    end,
  })
  if not made then
    return false, "Remote commands are off: " .. tostring(object):match("^[^\r\n]*")
  end
  cmd = object
  return true
end

-- Reboots once the flag is set and the program is at a safe point (the run loop and vault's worker call this). The flag is dropped when startup.lua
-- is no longer ours (the reboot would not bring the program back).
function M.checkRestart()
  if not restartFlag or not cmd then
    return
  end
  if not M.startupWritten() then
    restartFlag = false
    return
  end
  if not idle() then
    return
  end
  restartFlag = false
  -- A waiting pair request hears "timeout", the bye goes out, then the reboot.
  pcall(cmd.stop, cmd)
  if presence then pcall(presence.stop, presence) end
  reboot()
end

-- The loop vault main runs as a task after a successful start (not the extension hook `task`, which vault
-- would start before `start` has built the command object): every event goes to the command object; no
-- timer of its own.
function M.run()
  while true do
    local event, a, b, c = os.pullEvent()
    if cmd then
      cmd:handle(event, a, b, c)
      M.checkRestart()
    end
  end
end

-- Ends a waiting pair request (the requester hears "timeout") when vault stops.
function M.stop()
  if cmd then pcall(cmd.stop, cmd) end
end

-- Whether a restart is waiting for a safe point (tests, status).
function M.restartPending()
  return restartFlag == true
end

-- Extension hooks -----------------------------------------------------------------------------------------

function M.init(plusApi)
  api = plusApi
  cmd, restartFlag, inView, armed, shown, pairCount = nil, false, {}, {}, nil, 0
end

local function allowed(player)
  return cmd ~= nil and not api.isRemote(player)
end

-- Runs on vault's worker (hook `event`): the computer asked to pair or the request ended. A notice while one
-- waits, and the screens redraw.
local function onPairChange()
  local pending = waiting()
  if pending then
    api.notify("Computer #" .. pending.id .. " wants to pair. Open the Pair request tile.", nil, "Pair request")
  end
  api.refreshAll()
end

function M.tiles(player)
  if not allowed(player) then
    return {}
  end
  local tiles = {}
  if waiting() then
    tiles[#tiles + 1] = { name = "minecraft:lectern", key = PAIR_VIEW, label = "Pair request" }
  end
  if #cmd.trust:list() > 0 then
    tiles[#tiles + 1] = { name = "minecraft:comparator", key = REMOTES_VIEW, label = "Remotes" }
  end
  return tiles
end

local function setResults(player, entries, title)
  for _, entry in ipairs(entries) do entry.group = "remotes" end
  local ok, err = pcall(api.terminal.setResults, player, entries, { { id = "remotes", title = title } })
  if not ok then print("Remotes setResults failed: " .. tostring(err)) end
end

function M.render(player, viewKey)
  if viewKey ~= PAIR_VIEW and viewKey ~= REMOTES_VIEW then
    return false
  end
  local entries = { { name = "minecraft:arrow", key = BACK, label = "Back", count = 0, column = 9, row = 1 } }
  local title
  if not allowed(player) then
    title = "Not available here"
  elseif viewKey == PAIR_VIEW then
    local pending, number = waiting()
    if pending then
      title = "Pair with computer #" .. pending.id .. "?"
      entries[#entries + 1] = { name = "minecraft:emerald", key = ALLOW .. number, label = "Allow", count = 0 }
      entries[#entries + 1] = { name = "minecraft:barrier", key = DENY .. number, label = "Deny", count = 0 }
    else
      title = "No pair request"
    end
  else
    local ids = cmd.trust:list()
    title = #ids > 0 and ("Paired computers: " .. #ids) or "No paired computers"
    for _, id in ipairs(ids) do
      entries[#entries + 1] = { name = "minecraft:comparator", key = REMOTE_ID .. id, label = "Computer #" .. id, count = 0 }
    end
    if #ids > 0 then
      entries[#entries + 1] = {
        name = "minecraft:tnt", key = UNPAIR, count = 0,
        label = armed[player] and "Click again" or "Unpair all",
        tooltip = { armed[player] and "Click again to unpair every computer" or "Click twice to unpair every computer" },
      }
    end
  end
  setResults(player, entries, title)
  return true
end

local function leave(player)
  inView[player], armed[player] = nil, nil
  api.setView(player, nil)
  api.refreshPlayer(player)
end

local function decide(player, allow, number)
  local pending, current = waiting()
  if not pending or current ~= number then
    -- The request ended or another one replaced it: the tap meant for the old one decides nothing.
    api.refreshPlayer(player)
    return
  end
  cmd:decide(allow)
  inView[player] = nil
  api.setView(player, nil)
  if not allow then
    api.notify("Pairing denied", nil, "Pair request")
  elseif cmd.trust:has(pending.id) then
    api.notify("Paired with computer #" .. pending.id, nil, "Pair request")
  else
    api.notify("Could not pair computer #" .. pending.id .. ": the list is full or could not be saved", (colors or {}).orange, "Pair request")
  end
  api.refreshAll()
end

local function unpairAll(player)
  local count = #cmd.trust:list()
  local ok, why = cmd:unpairAll()
  armed[player] = nil
  if ok then
    api.notify("Unpaired " .. count .. " computer(s)", nil, "Remotes")
  else
    api.notify("Could not unpair: " .. tostring(why) .. ". " .. #cmd.trust:list() .. " computer(s) still command this vault.",
      (colors or {}).orange, "Remotes")
  end
  api.refreshAll()
end

local function ours(key)
  return key == PAIR_VIEW or key == REMOTES_VIEW or key == BACK or key == UNPAIR
    or key:sub(1, #ALLOW) == ALLOW or key:sub(1, #DENY) == DENY or key:sub(1, #REMOTE_ID) == REMOTE_ID
end

function M.menuClick(player, key, button)
  if not ours(key) then
    return false
  end
  if button ~= LEFT or not allowed(player) then
    return true
  end
  if key == PAIR_VIEW or key == REMOTES_VIEW then
    inView[player], armed[player] = key, nil
    api.setView(player, key)
    api.refreshPlayer(player)
  elseif key == BACK then
    if inView[player] then leave(player) end
  elseif not inView[player] then
    return true -- a stray tap from before the view was applied
  elseif key:sub(1, #ALLOW) == ALLOW then
    decide(player, true, key:sub(#ALLOW + 1))
  elseif key:sub(1, #DENY) == DENY then
    decide(player, false, key:sub(#DENY + 1))
  elseif key == UNPAIR and inView[player] == REMOTES_VIEW then
    if armed[player] then
      unpairAll(player)
    else
      armed[player] = true
      api.refreshPlayer(player)
    end
  end
  return true
end

function M.event(event, a, b)
  if event == PAIR_EVENT then
    if cmd then onPairChange() end
  elseif event == REFRESH_EVENT then
    if cmd then api.refreshAll() end
  elseif api and a == api.terminalName and (event == "terminal_close" or event == "terminal_open") then
    -- Close or a fresh open: the player is on the main view again (vault would keep the menu view otherwise).
    local wasIn = inView[b]
    inView[b], armed[b] = nil, nil
    if wasIn then
      api.setView(b, nil)
    end
  end
  return false
end

-- Another extension (or Back) moved the player off our view: forget it, and the armed Unpair all with it.
function M.view(player, oldKey, newKey)
  if newKey ~= PAIR_VIEW and newKey ~= REMOTES_VIEW then
    inView[player], armed[player] = nil, nil
  end
end

return M
