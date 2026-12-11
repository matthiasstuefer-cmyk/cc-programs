-- ui_lib.pair_prompt: the Allow/Deny prompt a machine shows when a computer asks to command it.
-- ui_lib never requires net_lib: the program passes its net_lib.command object (`cmd`), and this module
-- calls only cmd:pending() ({ id, expires } or nil) and cmd:decide(allow), and listens for the
-- "net_lib_pair" event that net_lib queues when a request arrives and when it ends.
--
--   Board programs:  merge pair_prompt.boardButtons(cmd) (nil when nothing is pending) into the board
--                    model's buttons, and rebuild the model with b:set on every "net_lib_pair" event.
--                    Show a short notice heading ("Pair request") and put pair_prompt.heading(pending) in
--                    notice.text, which the board wraps; a long heading would be cut off on a small screen.
--   Programs without a board (the tree farm):  run pair_prompt.dialog(cmd, opts) in parallel with the
--                    main loop; it blocks and returns only when the program is terminated. While
--                    pair_prompt.showing() is true the program must not draw on the same terminal.
local widgets = require("ui_lib.widgets")

local M = {}

local open = 0 -- dialogs currently on screen

-- The title of the prompt: the requester is shown as "Computer #N".
function M.heading(p)
  return "Computer #" .. tostring(p.id) .. " wants to command this machine"
end

-- True when a and b are the same pair request (same computer, same deadline).
local function sameRequest(a, b)
  return a ~= nil and b ~= nil and a.id == b.id and a.expires == b.expires
end

-- Decides only while the request the player saw is still the one waiting: a newer request from another
-- computer must never be allowed by a tap meant for the old one.
local function decideIfSame(cmd, shown, allow)
  if sameRequest(cmd:pending(), shown) then cmd:decide(allow) end
end

-- Deny and Allow buttons for a ui_lib board while a request waits; nil otherwise. The buttons are bound
-- to the request pending now.
function M.boardButtons(cmd)
  local shown = cmd:pending()
  if not shown then return nil end
  return {
    { label = "Deny", role = "bad", fn = function() decideIfSame(cmd, shown, false) end },
    { label = "Allow", role = "good", fn = function() decideIfSame(cmd, shown, true) end },
  }
end

-- True while a dialog is on screen, so the program pauses its own drawing.
function M.showing()
  return open > 0
end

-- Shows the menu for one pending request. Returns when the player decides or the request ends or is
-- replaced elsewhere: every event is followed by a check, so the menu never outlives its request.
local function ask(cmd, p, term, pull)
  local ended = false
  local ui = widgets.new(term, { pullEvent = function()
    local ev, p1, p2, p3, p4 = pull()
    if not sameRequest(cmd:pending(), p) then
      ended = true
      return "key", keys.tab -- the request is over: makes the menu return
    end
    return ev, p1, p2, p3, p4
  end })
  open = open + 1
  local ok, i, ch = pcall(ui.menu, ui, "Pair request", { "Deny", "Allow" }, {
    lines = { M.heading(p), "Allow lets it send commands to this machine." },
    hotkeys = { a = true, d = true },
    digits = false,
    footer = "Enter pick  Tab deny",
  })
  open = open - 1
  if not ok then error(i, 0) end
  if ended then return end
  -- A hotkey decides by itself (like UI:confirm); without one the highlighted row does. Tab means no.
  local allow
  if ch then allow = ch == "a" else allow = i == 2 end
  decideIfSame(cmd, p, allow)
end

-- The blocking form. opts: term (default term.current()), pullEvent (default os.pullEvent). Returns only
-- when the program is terminated.
function M.dialog(cmd, opts)
  opts = opts or {}
  local term = opts.term or _G.term.current()
  local source = opts.pullEvent or function(...) return os.pullEvent(...) end
  local function pull(...)
    local ev, p1, p2, p3, p4 = source(...)
    if ev == "terminate" then error("Terminated", 0) end
    return ev, p1, p2, p3, p4
  end
  local ok, err = pcall(function()
    while true do
      local p = cmd:pending()
      if p then
        ask(cmd, p, term, pull)
      else
        pull("net_lib_pair") -- idle: wakes only for the next request
      end
    end
  end)
  if not ok and err ~= "Terminated" then error(err, 0) end
end

return M
