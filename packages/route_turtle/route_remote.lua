-- program: route_remote
-- target: pocket
-- usage: route_remote [update]
-- requires: wireless or ender modem
-- Pocket remote for route turtles: pair with a turtle, watch its status, run and compose
-- jobs and programs, record by driving, answer its questions and recover a lost turtle.
-- This file is the screen router (Turtles, turtle menu, Status, Log); the other screens
-- live in src/lib/remote_*.lua. Keyboard first: arrows and Enter pick, Tab goes back.
-- Idle cost: only the open Status screen polls (every 2 s); everything else waits in
-- os.pullEvent.
-- Guard: an installer from before dependencies installs this package without turtle_lib once.
-- Say so in one line and stop; a second "install route_turtle" fetches it. Must stay the first library require.
-- "update" runs before the guards: it is how an old install gets its libraries.
local installerCall = require("src.lib.installer_call")
local installer = installerCall.run
if (...) == "update" then
  installer("route_turtle")
  return
end
-- Libraries are checked in order; the first missing one is named.
local missing = installerCall.guard("route_turtle", { "turtle_lib.pose", "ui_lib.style" }, require)
if missing then
  print(missing)
  return
end
local uiApp = require("ui_lib.app")
local route_client = require("src.lib.route_client")
local route_util = require("src.lib.route_util")
local remote_app = require("src.lib.remote_app")
local remote_compose = require("src.lib.remote_compose")
local remote_jobs = require("src.lib.remote_jobs")
local remote_record = require("src.lib.remote_record")
local remote_recover = require("src.lib.remote_recover")

local args = { ... }
-- Updates: see src/lib/installer_call.lua (dispatched above, before the library guards).

local CLIENT_FILE = "state/route/client.dat"
local POLL_SECS = 2
local LOG_ENTRIES = 50

local str = remote_app.str

local function findModem()
  return peripheral.find("modem", function(_, modem)
    return type(modem.isWireless) == "function" and modem.isWireless()
  end)
end

-- Pairing ------------------------------------------------------------------------------------

local function pairNew(app)
  local ui = app.ui
  ui:clear()
  ui:header("Pair a turtle")
  ui:message({ "Looking for turtles..." })
  local found, labels = {}, {}
  for _, id in ipairs(app.client:discover()) do
    if not app.ep:isPaired(id) then
      local data = app:call(id, "status", {}, remote_app.FAST)
      local label = data and str(data.label) or ("#" .. id)
      found[#found + 1] = { id = id, label = label }
      labels[#labels + 1] = label .. " (#" .. id .. ")"
    end
  end
  if #found == 0 then
    return ui:notice("Pair", { "No unpaired turtle answered.", "Is route_turtle running there, with a modem, in range?" })
  end
  local i = ui:menu("Pick the turtle", labels)
  if not i then
    return
  end
  local t = found[i]
  local code = ui:prompt("Code shown on " .. t.label .. " (press P there for a new one)", function(text)
    if text:match("^%d%d%d%d$") then
      return true
    end
    return false, "Four digits."
  end)
  if not code then
    return
  end
  local ok, label = app.client:pairId(t.id, code, remote_app.CALL)
  if not ok then
    return ui:notice("Pair", { "Not paired:", remote_app.errText(label) }, "bad")
  end
  app:setLabel(t.id, str(label) or t.label)
  ui:notice("Pair", { "Paired with " .. app:label(t.id) .. "." })
end

local function unpair(app, tid)
  local ui = app.ui
  if not ui:confirm("Unpair " .. app:label(tid) .. "?") then
    return false
  end
  local data, err = app:call(tid, "unpair", {})
  if not data and not ui:confirm("No answer (" .. err .. "). Forget it here anyway?") then
    return false
  end
  app:forget(tid)
  return true
end

-- Status -------------------------------------------------------------------------------------

local function statusFooter(st)
  local text = "A abort H home"
  if st and st.saved then
    text = text .. " R res"
  end
  if st and st.ask then
    text = text .. " Y ans"
  end
  return text
end

local function statusScreen(app, tid)
  local ui = app.ui
  local st, err, timer, due, note
  local function poll()
    local data, e = app:call(tid, "status", {}, remote_app.FAST)
    if data then
      st, err = remote_app.cleanStatus(data), nil
      app.seen = app.seen or {}
      app.seen[tid] = st
      if st.label then
        app:setLabel(tid, st.label)
      end
    else
      err = e
    end
    -- A request or another screen may swallow the timer: due catches up on any event.
    if timer then
      os.cancelTimer(timer)
    end
    due = os.clock() + POLL_SECS
    timer = os.startTimer(POLL_SECS)
  end
  local function act(msgType, body, title)
    local data, e = app:call(tid, msgType, body or {})
    if not data then
      ui:notice(title, { e }, "bad")
    elseif msgType == "abort" then
      ui:notice(title, { data.cancelled and ("Discarded the stopped job " .. (str(data.cancelled) or "") .. ".")
        or "Stopping after this step; then it goes home." })
    end
  end
  poll()
  while true do
    ui:clear()
    ui:header("Status: " .. app:label(tid), remote_app.statusState(st, err))
    local lines = st and remote_app.statusLines(st) or { "No status yet." }
    local p = app.progress and app.progress[tid]
    if st and st.job and p and p.text then
      lines[#lines + 1] = "Now: " .. p.text
    end
    if err then
      lines[#lines + 1] = "! " .. err
    end
    -- A notice is shown on this screen until it is left, and cleared from the app.
    note, app.notice = app.notice or note, nil
    if note then
      lines[#lines + 1] = note
    end
    ui:message(lines, nil, 2)
    ui:footer(statusFooter(st))
    local ev, p1 = ui.pull()
    local ch = ev == "char" and tostring(p1):lower() or nil
    if ev == "key" and p1 == keys.tab then
      os.cancelTimer(timer)
      return
    elseif ch == "a" then
      if ui:confirm("Abort? It stops after the current step and goes home.") then
        act("abort", {}, "Abort")
      end
      poll()
    elseif ch == "h" then
      act("home", {}, "Home")
      poll()
    elseif ch == "r" and st and st.saved then
      act("run", { resume = true }, "Resume")
      poll()
    elseif ch == "y" and st and st.ask then
      remote_recover.answer(app, tid, st.ask)
      poll()
    elseif (ev == "timer" and p1 == timer) or os.clock() >= due then
      poll()
    end
  end
end

-- Log ----------------------------------------------------------------------------------------

local KINDS = { take = true, drop = true, note = true, skipped = true }

local function logLines(data)
  local lines = { "Totals of the last run:" }
  local items = {}
  for item, t in pairs(type(data.totals) == "table" and data.totals or {}) do
    if route_util.validItem(item) and type(t) == "table" then
      items[#items + 1] = item
    end
  end
  table.sort(items)
  for _, item in ipairs(items) do
    local t = data.totals[item]
    lines[#lines + 1] = remote_compose.short(item) .. " +" .. tostring(route_util.isInt(t.taken) and t.taken or 0)
      .. " -" .. tostring(route_util.isInt(t.dropped) and t.dropped or 0)
  end
  if #items == 0 then
    lines[#lines + 1] = "  none"
  end
  lines[#lines + 1] = "Newest first:"
  for _, e in ipairs(type(data.entries) == "table" and data.entries or {}) do
    if type(e) == "table" and KINDS[e.kind] then
      if e.kind == "note" then
        lines[#lines + 1] = "note " .. (str(e.text) or "")
      else
        local item = route_util.validItem(e.item) and remote_compose.short(e.item) or ""
        local n = route_util.isInt(e.count) and (e.count .. " ") or ""
        lines[#lines + 1] = e.kind .. " " .. n .. item .. " " .. (str(e.from, 16) or "") .. ">" .. (str(e.to, 16) or "")
      end
    end
  end
  return lines
end

local function logScreen(app, tid)
  local data, err = app:call(tid, "log_get", { n = LOG_ENTRIES })
  if not data then
    return app.ui:notice("Log", { err }, "bad")
  end
  app.ui:scroll("Log: " .. app:label(tid), logLines(data))
end

-- Menus --------------------------------------------------------------------------------------

local TURTLE_MENU = { "Status", "Programs", "Library", "Record", "Log", "Recover", "Unpair" }

local function turtleMenu(app, tid)
  local sel = 1
  while true do
    local i = app.ui:menu(app:label(tid), TURTLE_MENU, { selected = sel })
    if not i then
      return
    end
    sel = i
    local pick = TURTLE_MENU[i]
    if pick == "Status" then
      statusScreen(app, tid)
    elseif pick == "Programs" then
      remote_jobs.programs(app, tid)
    elseif pick == "Library" then
      remote_jobs.library(app, tid)
    elseif pick == "Record" then
      remote_record.screen(app, tid)
    elseif pick == "Log" then
      logScreen(app, tid)
    elseif pick == "Recover" then
      remote_recover.screen(app, tid)
    elseif pick == "Unpair" and unpair(app, tid) then
      return
    end
  end
end

local function stateWord(st)
  if not st then
    return ""
  elseif st.busy then
    return " busy"
  elseif st.recording then
    return " rec"
  elseif st.poseState == "unknown" then
    return " lost"
  end
  return " idle"
end

-- firstLines: shown above the menu on its first showing only (the installer's update lines).
local function turtles(app, firstLines)
  local sel = 1
  while true do
    local list, items = app:turtles(), {}
    for i, t in ipairs(list) do
      items[i] = t.label .. stateWord(app.seen and app.seen[t.id])
    end
    items[#items + 1] = "+ Pair new"
    local note = app.notice
    app.notice = nil
    local lines = firstLines or {}
    firstLines = nil
    if note then
      lines[#lines + 1] = note
    end
    local i = app.ui:menu("Turtles", items, { selected = sel, footer = "Enter open  Tab quit",
      lines = #lines > 0 and lines or nil })
    if not i then
      return
    end
    sel = i
    if list[i] then
      turtleMenu(app, list[i].id)
    else
      pairNew(app)
    end
  end
end

-- The installer's check prints "Update available" lines; the Turtles menu's first redraw would wipe them, so
-- they are captured (whole, on a wide invisible window) and shown above that menu, its first screen.
local updateLines

local function main()
  local modem = findModem()
  if not modem then
    print("route_remote needs a wireless or ender modem (a pocket with a wireless upgrade).")
    return
  end
  rednet.open(peripheral.getName(modem))
  local client = route_client.new({ rednet = rednet, selfId = os.getComputerID(), pairingPath = CLIENT_FILE })
  local screen = type(term.current) == "function" and term.current() or term
  local app = remote_app.new({ term = screen, client = client, onAsk = remote_recover.answer })
  local ok, err = pcall(turtles, app, updateLines)
  updateLines = nil
  screen.clear()
  screen.setCursorPos(1, 1)
  if not ok then
    error(err, 0)
  end
end

updateLines = uiApp.updateLines(installer, "route_turtle")

-- Like the turtle programs: a crash ends on the ui_lib error screen (R retry, Q quit) instead of a
-- stack trace; Ctrl+T prints "route_remote stopped.".
uiApp.run("route_remote", main)
